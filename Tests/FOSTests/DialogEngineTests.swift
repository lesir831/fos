import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import FOS

final class DialogEngineTests: XCTestCase {
    // MARK: - AccessibilityHelper Pure Utilities

    func testScreenLockDictionaryParsing() {
        XCTAssertFalse(AccessibilityHelper.isScreenLocked(sessionDictionary: nil))
        XCTAssertFalse(AccessibilityHelper.isScreenLocked(sessionDictionary: [:]))
        XCTAssertFalse(AccessibilityHelper.isScreenLocked(sessionDictionary: ["CGSSessionScreenIsLocked": false]))
        XCTAssertFalse(AccessibilityHelper.isScreenLocked(sessionDictionary: ["CGSSessionScreenIsLocked": 0]))
        XCTAssertFalse(AccessibilityHelper.isScreenLocked(sessionDictionary: ["CGSSessionScreenIsLocked": NSNumber(value: false)]))

        XCTAssertTrue(AccessibilityHelper.isScreenLocked(sessionDictionary: ["CGSSessionScreenIsLocked": true]))
        XCTAssertTrue(AccessibilityHelper.isScreenLocked(sessionDictionary: ["CGSSessionScreenIsLocked": 1]))
        XCTAssertTrue(AccessibilityHelper.isScreenLocked(sessionDictionary: ["CGSSessionScreenIsLocked": NSNumber(value: true)]))
        XCTAssertEqual(
            AccessibilityHelper.accessibilitySettingsURL.absoluteString,
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        )
    }

    func testCGWindowListNumberMatching() {
        let targetFrame = CGRect(x: 120, y: 150, width: 760, height: 480)
        let windowList: [[String: Any]] = [
            [
                kCGWindowOwnerPID as String: NSNumber(value: 9999),
                kCGWindowNumber as String: NSNumber(value: 101),
                kCGWindowBounds as String: CGRect(x: 120, y: 150, width: 760, height: 480).dictionaryRepresentation
            ],
            [
                kCGWindowOwnerPID as String: NSNumber(value: 4242),
                kCGWindowNumber as String: NSNumber(value: 202),
                kCGWindowBounds as String: CGRect(x: 124, y: 153, width: 760, height: 480).dictionaryRepresentation
            ],
            [
                kCGWindowOwnerPID as String: NSNumber(value: 4242),
                kCGWindowNumber as String: NSNumber(value: 303),
                kCGWindowBounds as String: CGRect(x: 121, y: 150, width: 760, height: 480).dictionaryRepresentation
            ],
            [
                kCGWindowOwnerPID as String: NSNumber(value: 4242),
                kCGWindowNumber as String: NSNumber(value: 404),
                kCGWindowBounds as String: CGRect(x: 500, y: 500, width: 760, height: 480).dictionaryRepresentation
            ]
        ]

        // Picks closest window belonging to PID 4242 (303 has delta 1 vs 202 delta 7)
        let matched = AccessibilityHelper.matchWindowNumber(
            in: windowList,
            ownerPID: 4242,
            axFrame: targetFrame,
            tolerance: 6.0
        )
        XCTAssertEqual(matched, 303)

        // Unmatched PID returns nil
        XCTAssertNil(
            AccessibilityHelper.matchWindowNumber(
                in: windowList,
                ownerPID: 1111,
                axFrame: targetFrame,
                tolerance: 6.0
            )
        )

        // Frame outside tolerance returns nil
        XCTAssertNil(
            AccessibilityHelper.matchWindowNumber(
                in: windowList,
                ownerPID: 4242,
                axFrame: CGRect(x: 0, y: 0, width: 300, height: 300),
                tolerance: 6.0
            )
        )
    }

    // MARK: - DialogDetector: Primary Identifier, Locale Independence & Coordinate Conversion

    func testDetectOpenAndSavePanelsByExactAXIdentifierAndConvertCoordinates() {
        let detector = DialogDetector()

        // Chinese locale ("打开") standalone Open panel
        let openPanel = AXNodeSnapshot(
            role: "AXWindow",
            subrole: "AXDialog",
            identifier: "open-panel",
            title: "打开",
            axFrame: CGRect(x: 100, y: 120, width: 800, height: 500),
            pid: 5001,
            children: [
                AXNodeSnapshot(role: "AXRemoteView", pid: 7777) // Powerbox XPC child PID
            ]
        )
        let appNode = AXNodeSnapshot(
            role: "AXApplication",
            pid: 5001,
            focusedWindow: openPanel,
            windows: [openPanel]
        )

        let detected = detector.detectDialog(
            inApp: appNode,
            appPID: 5001,
            appBundleID: "com.apple.TextEdit",
            appName: "文本编辑",
            primaryScreenHeight: 982,
            windowNumberResolver: { _, _ in 8844 }
        )

        XCTAssertNotNil(detected)
        XCTAssertEqual(detected?.info.dialogKind, .open)
        XCTAssertEqual(detected?.info.title, "打开")
        XCTAssertEqual(detected?.info.pid, 5001)
        XCTAssertEqual(detected?.info.hostAppPID, 5001)
        XCTAssertTrue(detected?.info.isPowerboxPanel == true)
        XCTAssertFalse(detected?.info.isSheet == true)
        XCTAssertEqual(detected?.info.windowNumber, 8844)
        // Quartz (100, 120, 800, 500) on 982pt screen -> AppKit y = 982 - (120 + 500) = 362
        XCTAssertEqual(detected?.info.frame, CGRect(x: 100, y: 362, width: 800, height: 500))
        XCTAssertTrue(detected?.matchedByIdentifier == true)
    }

    func testDetectAttachedSaveSheetOnDocumentWindow() {
        let detector = DialogDetector()

        let saveSheet = AXNodeSnapshot(
            role: "AXSheet",
            subrole: "AXSheet",
            identifier: "save-panel",
            title: "存储",
            axFrame: CGRect(x: 240, y: 180, width: 720, height: 460),
            pid: 5002
        )
        let documentWindow = AXNodeSnapshot(
            role: "AXWindow",
            subrole: "AXStandardWindow",
            title: "Untitled.txt",
            axFrame: CGRect(x: 100, y: 100, width: 1000, height: 700),
            pid: 5002,
            sheets: [saveSheet]
        )
        let appNode = AXNodeSnapshot(
            role: "AXApplication",
            pid: 5002,
            focusedWindow: documentWindow,
            windows: [documentWindow]
        )

        let detected = detector.detectDialog(
            inApp: appNode,
            appPID: 5002,
            appBundleID: "com.apple.Preview",
            appName: "Preview",
            primaryScreenHeight: 1000
        )

        XCTAssertNotNil(detected)
        XCTAssertEqual(detected?.info.dialogKind, .save)
        XCTAssertTrue(detected?.info.isSheet == true)
        // Should report the sheet's frame (1000 - (180 + 460) = 360), not the parent document window's frame
        XCTAssertEqual(detected?.info.frame, CGRect(x: 240, y: 360, width: 720, height: 460))
    }

    // MARK: - DialogDetector: Structural Fallback, Bounded BFS & Exclusions

    func testStructuralFallbackDetectsElectronAndChromiumSaveAndOpenSheets() {
        let detector = DialogDetector()

        // Electron Save dialog without AXIdentifier == "save-panel"
        let electronSave = AXNodeSnapshot(
            role: "AXWindow",
            subrole: "AXDialog",
            title: "导出文件",
            axFrame: CGRect(x: 200, y: 200, width: 680, height: 440),
            pid: 6001,
            children: [
                AXNodeSnapshot(role: "AXGroup", children: [
                    AXNodeSnapshot(role: "AXTextField", identifier: "saveAsNameTextField"),
                    AXNodeSnapshot(role: "AXPopUpButton", identifier: "ContentTypesPopup"),
                    AXNodeSnapshot(role: "AXButton", identifier: "NewFolderButton"),
                    AXNodeSnapshot(role: "AXButton", identifier: "OKButton"),
                    AXNodeSnapshot(role: "AXButton", identifier: "CancelButton")
                ])
            ]
        )
        let saveMatch = detector.classifyWindow(electronSave, appBundleID: "com.microsoft.VSCode")
        XCTAssertEqual(saveMatch?.dialogKind, .save)
        XCTAssertEqual(saveMatch?.matchedByIdentifier, false)

        // Chromium Open sheet with AXSplitGroup + AXOutline + OKButton + CancelButton
        let chromiumOpenSheet = AXNodeSnapshot(
            role: "AXSheet",
            subrole: "AXSheet",
            axFrame: CGRect(x: 150, y: 150, width: 740, height: 480),
            pid: 6002,
            children: [
                AXNodeSnapshot(role: "AXSplitGroup", children: [
                    AXNodeSnapshot(role: "AXOutline", identifier: "sidebar"),
                    AXNodeSnapshot(role: "AXScrollArea", identifier: "Browser Content View")
                ]),
                AXNodeSnapshot(role: "AXButton", identifier: "OKButton"),
                AXNodeSnapshot(role: "AXButton", identifier: "CancelButton")
            ]
        )
        let openMatch = detector.classifyWindow(chromiumOpenSheet, appBundleID: "com.google.Chrome")
        XCTAssertEqual(openMatch?.dialogKind, .open)
        XCTAssertEqual(openMatch?.isSheet, true)

        // Custom Open panel with navViewContainer + ListView + OptionsButton
        let navOpen = AXNodeSnapshot(
            role: "AXWindow",
            subrole: "AXDialog",
            axFrame: CGRect(x: 100, y: 100, width: 700, height: 450),
            pid: 6003,
            children: [
                AXNodeSnapshot(role: "AXGroup", identifier: "navViewContainer", children: [
                    AXNodeSnapshot(role: "AXOutline", identifier: "ListView")
                ]),
                AXNodeSnapshot(role: "AXButton", identifier: "OptionsButton")
            ]
        )
        XCTAssertEqual(detector.classifyWindow(navOpen, appBundleID: "org.custom.app")?.dialogKind, .open)
    }

    func testFinderBrowserWindowsAreExcludedWhileExplicitFinderOpenPanelMatches() {
        let detector = DialogDetector()

        // Standard Finder browser window has AXSplitGroup, AXOutline, sidebar, ListView, Browser Content View
        let finderBrowserWindow = AXNodeSnapshot(
            role: "AXWindow",
            subrole: "AXStandardWindow",
            identifier: "FinderWindow",
            title: "fos",
            axFrame: CGRect(x: 120, y: 120, width: 900, height: 600),
            pid: 1473,
            children: [
                AXNodeSnapshot(role: "AXSplitGroup", children: [
                    AXNodeSnapshot(role: "AXOutline", identifier: "sidebar", children: [
                        AXNodeSnapshot(role: "AXRow", identifier: "SidebarItem")
                    ]),
                    AXNodeSnapshot(role: "AXScrollArea", identifier: "Browser Content View", children: [
                        AXNodeSnapshot(role: "AXOutline", identifier: "ListView")
                    ])
                ]),
                AXNodeSnapshot(role: "AXButton", identifier: "OKButton"),
                AXNodeSnapshot(role: "AXButton", identifier: "CancelButton")
            ]
        )

        // MUST reject normal Finder window!
        XCTAssertNil(detector.classifyWindow(finderBrowserWindow, appBundleID: "com.apple.finder"))
        XCTAssertNil(detector.classifyWindow(finderBrowserWindow, appBundleID: "COM.APPLE.FINDER"))

        // Explicit open-panel in Finder (e.g. "Choose Application...") still matches
        let finderExplicitOpen = AXNodeSnapshot(
            role: "AXWindow",
            subrole: "AXDialog",
            identifier: "open-panel",
            axFrame: CGRect(x: 200, y: 200, width: 700, height: 480),
            pid: 1473
        )
        XCTAssertEqual(detector.classifyWindow(finderExplicitOpen, appBundleID: "com.apple.finder")?.dialogKind, .open)
    }

    func testNonDialogWindowsRedactedStubsAndFOSChromeAreRejected() {
        let detector = DialogDetector()

        // 1. Screen-lock redacted AXApplication stub
        let redactedStub = AXNodeSnapshot(
            role: "AXApplication",
            identifier: "open-panel",
            axFrame: CGRect(x: 100, y: 100, width: 800, height: 500),
            pid: 5000
        )
        XCTAssertNil(detector.classifyWindow(redactedStub, appBundleID: "com.apple.TextEdit"))

        // 2. Simple modal alert (OK + Cancel, no file browser views)
        let modalAlert = AXNodeSnapshot(
            role: "AXWindow",
            subrole: "AXDialog",
            title: "Save Changes?",
            axFrame: CGRect(x: 300, y: 300, width: 420, height: 180),
            pid: 5000,
            children: [
                AXNodeSnapshot(role: "AXButton", identifier: "OKButton"),
                AXNodeSnapshot(role: "AXButton", identifier: "CancelButton")
            ]
        )
        XCTAssertNil(detector.classifyWindow(modalAlert, appBundleID: "com.apple.TextEdit"))

        // 3. Minimized open-panel
        let minimizedPanel = AXNodeSnapshot(
            role: "AXWindow",
            identifier: "open-panel",
            isMinimized: true,
            axFrame: CGRect(x: 100, y: 100, width: 700, height: 500),
            pid: 5000
        )
        XCTAssertNil(detector.classifyWindow(minimizedPanel, appBundleID: "com.apple.TextEdit"))

        // 4. FOS's own chrome windows must be ignored, while FOS's own Test Open Panel IS detected
        //    even when FOSFloatingBarPanel is the focused window!
        let fosFloatingBar = AXNodeSnapshot(
            role: "AXWindow",
            subrole: "AXDialog",
            identifier: "FOSFloatingBarPanel",
            axFrame: CGRect(x: 100, y: 620, width: 760, height: 260),
            pid: 9000
        )
        let fosPrefs = AXNodeSnapshot(
            role: "AXWindow",
            subrole: "AXStandardWindow",
            identifier: "FOSPreferencesWindow",
            axFrame: CGRect(x: 200, y: 200, width: 520, height: 560),
            pid: 9000
        )
        let fosTestOpenPanel = AXNodeSnapshot(
            role: "AXWindow",
            subrole: "AXDialog",
            identifier: "open-panel",
            title: "打开",
            axFrame: CGRect(x: 100, y: 120, width: 760, height: 480),
            pid: 9000
        )
        let fosAppNode = AXNodeSnapshot(
            role: "AXApplication",
            pid: 9000,
            focusedWindow: fosFloatingBar,
            mainWindow: fosPrefs,
            windows: [fosFloatingBar, fosPrefs, fosTestOpenPanel]
        )

        XCTAssertNil(detector.classifyWindow(fosFloatingBar, appBundleID: "net.lesir.fos"))
        XCTAssertNil(detector.classifyWindow(fosPrefs, appBundleID: "net.lesir.fos"))

        let fosDetected = detector.detectDialog(
            inApp: fosAppNode,
            appPID: 9000,
            appBundleID: "net.lesir.fos",
            appName: "FOS",
            primaryScreenHeight: 1000
        )
        XCTAssertEqual(fosDetected?.info.dialogKind, .open)
        XCTAssertEqual(fosDetected?.info.pid, 9000)
        XCTAssertEqual(fosDetected?.info.frame, CGRect(x: 100, y: 400, width: 760, height: 480))

        // 5. FOS TestDialogHelper custom panel identifiers (`FOSTestOpenPanel` / `FOSTestSavePanel`)
        let customTestOpen = AXNodeSnapshot(
            role: "AXWindow",
            subrole: "AXDialog",
            identifier: "FOSTestOpenPanel",
            title: "FOS 测试打开对话框",
            axFrame: CGRect(x: 150, y: 150, width: 720, height: 460),
            pid: 9000
        )
        let customTestSave = AXNodeSnapshot(
            role: "AXWindow",
            subrole: "AXDialog",
            identifier: "FOSTestSavePanel",
            title: "FOS 测试保存对话框",
            axFrame: CGRect(x: 150, y: 150, width: 720, height: 460),
            pid: 9000
        )
        XCTAssertEqual(detector.classifyWindow(customTestOpen, appBundleID: "net.lesir.fos")?.dialogKind, .open)
        XCTAssertEqual(detector.classifyWindow(customTestSave, appBundleID: "net.lesir.fos")?.dialogKind, .save)
    }

    func testStructuralBFSRespectsDepthAndNodeBudget() {
        let detector = DialogDetector(maxSearchDepth: 8, maxVisitedNodes: 120)

        // Build a 12-level deep chain where saveAsNameTextField sits beyond depth 8
        var leaf = AXNodeSnapshot(role: "AXTextField", identifier: "saveAsNameTextField")
        for _ in 0..<11 {
            leaf = AXNodeSnapshot(role: "AXGroup", children: [leaf])
        }
        let deepWindow = AXNodeSnapshot(
            role: "AXWindow",
            subrole: "AXDialog",
            axFrame: CGRect(x: 100, y: 100, width: 640, height: 420),
            pid: 5100,
            children: [leaf]
        )
        XCTAssertNil(detector.classifyWindow(deepWindow, appBundleID: "com.example.deep"))

        // Build a wide tree of 200 dummy nodes before a signal -> budget of 120 stops before reaching index 199
        var wideChildren: [AXNodeSnapshot] = (0..<200).map { _ in
            AXNodeSnapshot(role: "AXStaticText")
        }
        wideChildren.append(AXNodeSnapshot(role: "AXTextField", identifier: "saveAsNameTextField"))
        let wideWindow = AXNodeSnapshot(
            role: "AXWindow",
            subrole: "AXDialog",
            axFrame: CGRect(x: 100, y: 100, width: 640, height: 420),
            pid: 5101,
            children: wideChildren
        )
        XCTAssertNil(detector.classifyWindow(wideWindow, appBundleID: "com.example.wide"))
    }

    func testGoToWindowDetectionAndNonConfusionWithSaveAsNameField() {
        let detector = DialogDetector()

        // 1. Modern macOS 27.2.1 GoToWindow + PathTextField via system-wide focused element
        let pathField = AXNodeSnapshot(role: "AXTextField", identifier: "PathTextField")
        let goToWin = AXNodeSnapshot(
            role: "AXWindow",
            identifier: "GoToWindow",
            children: [pathField]
        )
        let focusedMatch = detector.detectGoToUI(focusedElement: pathField, appNode: nil)
        XCTAssertNotNil(focusedMatch)
        XCTAssertTrue(focusedMatch?.isExactGoToWindow == true)
        XCTAssertTrue(focusedMatch?.container.isSameNode(as: goToWin) == true)
        XCTAssertTrue(focusedMatch?.pathTextField?.isSameNode(as: pathField) == true)

        // 2. Save panel containing saveAsNameTextField and AXSearchField MUST NOT be detected as GoToWindow
        let saveAsField = AXNodeSnapshot(role: "AXTextField", identifier: "saveAsNameTextField")
        let searchField = AXNodeSnapshot(role: "AXTextField", subrole: "AXSearchField", identifier: "SearchField")
        let savePanel = AXNodeSnapshot(
            role: "AXWindow",
            identifier: "save-panel",
            children: [saveAsField, searchField]
        )
        let appWithoutGoTo = AXNodeSnapshot(
            role: "AXApplication",
            focusedWindow: savePanel,
            windows: [savePanel]
        )
        XCTAssertNil(detector.detectGoToUI(focusedElement: saveAsField, appNode: appWithoutGoTo))
        XCTAssertNil(detector.detectGoToUI(focusedElement: searchField, appNode: appWithoutGoTo))

        // 3. Legacy AXSheet with AXComboBox attached to open-panel
        let legacyCombo = AXNodeSnapshot(role: "AXComboBox")
        let legacyGoToSheet = AXNodeSnapshot(role: "AXSheet", children: [legacyCombo])
        let openPanelWithSheet = AXNodeSnapshot(
            role: "AXWindow",
            identifier: "open-panel",
            sheets: [legacyGoToSheet]
        )
        let appWithLegacyGoTo = AXNodeSnapshot(
            role: "AXApplication",
            focusedWindow: openPanelWithSheet,
            windows: [openPanelWithSheet]
        )
        let legacyMatch = detector.detectGoToUI(focusedElement: nil, appNode: appWithLegacyGoTo)
        XCTAssertNotNil(legacyMatch)
        XCTAssertTrue(legacyMatch?.pathTextField?.isSameNode(as: legacyCombo) == true)
    }

    // MARK: - DialogMonitor Lifecycle, Self-Process Focus Guard & Screen Lock Guard

    @MainActor
    func testDialogMonitorLifecycleThresholdSelfFocusAndScreenLock() {
        let env = MockDialogMonitoringEnvironment(ownPID: 9999)
        let monitor = DialogMonitor(
            environment: env,
            idlePollInterval: 0.25,
            activePollInterval: 0.08,
            frameChangeThreshold: 0.5
        )
        let delegate = RecordingDialogTrackingDelegate()
        monitor.delegate = delegate

        let textEdit = RunningAppSnapshot(pid: 5000, bundleIdentifier: "com.apple.TextEdit", localizedName: "TextEdit")
        let fosApp = RunningAppSnapshot(pid: 9999, bundleIdentifier: "net.lesir.fos", localizedName: "FOS")
        let safari = RunningAppSnapshot(pid: 6000, bundleIdentifier: "com.apple.Safari", localizedName: "Safari")

        let initialDialog = OpenSaveDialogInfo(
            pid: 5000,
            hostAppPID: 5000,
            appBundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            dialogKind: .save,
            frame: CGRect(x: 100, y: 300, width: 700, height: 450),
            windowNumber: 42,
            title: "存储",
            isSheet: false,
            isPowerboxPanel: true
        )

        env.registerApp(textEdit)
        env.registerApp(fosApp)
        env.registerApp(safari)
        env.frontmostApp = textEdit
        env.dialogsByPID[5000] = initialDialog

        monitor.start()
        XCTAssertTrue(monitor.isRunning)
        XCTAssertEqual(delegate.appeared, [initialDialog])
        XCTAssertEqual(monitor.activeDialog, initialDialog)
        // Adaptive poll switched to active 80ms cadence
        XCTAssertEqual(monitor.currentPollInterval ?? 0, 0.08, accuracy: 0.001)

        // Sub-threshold jitter (0.4pt) must NOT emit dialogDidMoveOrResize
        let jitterDialog = OpenSaveDialogInfo(
            pid: 5000,
            hostAppPID: 5000,
            appBundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            dialogKind: .save,
            frame: CGRect(x: 100.4, y: 300.2, width: 700, height: 450),
            windowNumber: 42,
            title: "存储",
            isSheet: false,
            isPowerboxPanel: true
        )
        env.dialogsByPID[5000] = jitterDialog
        monitor.refreshNow()
        XCTAssertTrue(delegate.movedOrResized.isEmpty)

        // Real move (> 0.5pt) emits dialogDidMoveOrResize
        let movedDialog = OpenSaveDialogInfo(
            pid: 5000,
            hostAppPID: 5000,
            appBundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            dialogKind: .save,
            frame: CGRect(x: 140, y: 310, width: 720, height: 450),
            windowNumber: 42,
            title: "存储",
            isSheet: false,
            isPowerboxPanel: true
        )
        env.dialogsByPID[5000] = movedDialog
        monitor.refreshNow()
        XCTAssertEqual(delegate.movedOrResized, [movedDialog])
        XCTAssertEqual(monitor.activeDialog, movedDialog)

        // User focuses FOS floating filter bar (ownPID becomes frontmost): MUST NOT dismiss TextEdit's dialog!
        env.frontmostApp = fosApp
        env.isOwnFloatingBarFocused = true
        env.simulateAppActivation(fosApp)
        monitor.refreshNow()
        XCTAssertTrue(delegate.disappeared.isEmpty)
        XCTAssertEqual(monitor.activeDialog, movedDialog)

        // Screen locks: polling must be skipped cleanly without losing activeDialog or crashing
        env.screenLocked = true
        env.dialogsByPID[5000] = nil
        let callsBeforeLock = env.detectDialogCallCount
        monitor.refreshNow()
        XCTAssertEqual(env.detectDialogCallCount, callsBeforeLock)
        XCTAssertEqual(monitor.activeDialog, movedDialog)

        // Screen unlocks while dialog was closed: now emits dialogDidDisappear and returns to 250ms idle poll
        env.screenLocked = false
        monitor.refreshNow()
        XCTAssertEqual(delegate.disappeared, [movedDialog])
        XCTAssertNil(monitor.activeDialog)
        XCTAssertEqual(monitor.currentPollInterval ?? 0, 0.25, accuracy: 0.001)

        // FOS presents its own built-in "Test Open Dialog" (NSOpenPanel): MUST be detected!
        env.isOwnFloatingBarFocused = false
        env.isOwnApplicationActive = true
        let fosTestDialog = OpenSaveDialogInfo(
            pid: 9999,
            hostAppPID: 9999,
            appBundleID: "net.lesir.fos",
            appName: "FOS",
            dialogKind: .open,
            frame: CGRect(x: 200, y: 250, width: 760, height: 480),
            windowNumber: 77,
            title: "打开",
            isSheet: false,
            isPowerboxPanel: true
        )
        env.dialogsByPID[9999] = fosTestDialog
        monitor.refreshNow()
        XCTAssertEqual(delegate.appeared.last, fosTestDialog)
        XCTAssertEqual(monitor.activeDialog, fosTestDialog)

        // Switching to Safari (no dialog) clears FOS test dialog immediately
        env.dialogsByPID[9999] = nil
        env.frontmostApp = safari
        env.isOwnApplicationActive = false
        env.simulateAppActivation(safari)
        XCTAssertEqual(delegate.disappeared.last, fosTestDialog)
        XCTAssertNil(monitor.activeDialog)

        monitor.stop()
        XCTAssertFalse(monitor.isRunning)
        XCTAssertNil(monitor.currentPollInterval)
    }

    @MainActor
    func testDialogMonitorDialogSwitchAndStopEmitsDisappear() {
        let env = MockDialogMonitoringEnvironment(ownPID: 9999)
        let monitor = DialogMonitor(environment: env)
        let delegate = RecordingDialogTrackingDelegate()
        monitor.delegate = delegate

        let appA = RunningAppSnapshot(pid: 7001, bundleIdentifier: "com.example.AppA", localizedName: "AppA")
        let appB = RunningAppSnapshot(pid: 7002, bundleIdentifier: "com.example.AppB", localizedName: "AppB")
        let dialogA = OpenSaveDialogInfo(
            pid: 7001,
            appBundleID: "com.example.AppA",
            appName: "AppA",
            dialogKind: .open,
            frame: CGRect(x: 100, y: 200, width: 700, height: 450),
            windowNumber: 1001
        )
        let dialogB = OpenSaveDialogInfo(
            pid: 7002,
            appBundleID: "com.example.AppB",
            appName: "AppB",
            dialogKind: .save,
            frame: CGRect(x: 150, y: 220, width: 720, height: 480),
            windowNumber: 2002
        )

        env.registerApp(appA)
        env.registerApp(appB)
        env.frontmostApp = appA
        env.dialogsByPID[7001] = dialogA
        env.dialogsByPID[7002] = dialogB

        monitor.start()
        XCTAssertEqual(delegate.appeared, [dialogA])
        XCTAssertTrue(delegate.disappeared.isEmpty)

        // Switching directly to AppB's Save dialog must disappear A and appear B
        env.frontmostApp = appB
        monitor.refreshNow()
        XCTAssertEqual(delegate.disappeared, [dialogA])
        XCTAssertEqual(delegate.appeared, [dialogA, dialogB])
        XCTAssertEqual(monitor.activeDialog, dialogB)

        // Calling stop() while dialogB is active must emit dialogDidDisappear(dialogB)
        monitor.stop()
        XCTAssertEqual(delegate.disappeared, [dialogA, dialogB])
        XCTAssertNil(monitor.activeDialog)
    }

    @MainActor
    func testDialogMonitorDetectsOwnAppKitTestPanelsWhenAccessibilityUntrusted() {
        let env = MockDialogMonitoringEnvironment(ownPID: 9999)
        env.isAccessibilityTrusted = false

        let fosApp = RunningAppSnapshot(pid: 9999, bundleIdentifier: "net.lesir.fos", localizedName: "FOS")
        let textEdit = RunningAppSnapshot(pid: 5000, bundleIdentifier: "com.apple.TextEdit", localizedName: "TextEdit")
        env.registerApp(fosApp)
        env.registerApp(textEdit)
        env.frontmostApp = fosApp
        env.isOwnApplicationActive = true
        env.dialogsByPID[5000] = OpenSaveDialogInfo(
            pid: 5000,
            appBundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            dialogKind: .open,
            frame: CGRect(x: 100, y: 200, width: 700, height: 450),
            windowNumber: 11
        )

        let ownTestDialog = OpenSaveDialogInfo(
            pid: 9999,
            appBundleID: "net.lesir.fos",
            appName: "FOS",
            dialogKind: .open,
            frame: CGRect(x: 180, y: 260, width: 740, height: 480),
            windowNumber: 88,
            title: "FOS 测试打开对话框"
        )
        env.ownAppKitDialog = ownTestDialog

        let monitor = DialogMonitor(
            environment: env,
            idlePollInterval: 0.25,
            activePollInterval: 0.08
        )
        let delegate = RecordingDialogTrackingDelegate()
        monitor.delegate = delegate

        monitor.start()

        // Must NEVER query foreign AX or install AX observers while untrusted
        XCTAssertEqual(env.detectDialogCallCount, 0)
        XCTAssertEqual(env.updateAXObserversCallCount, 0)

        // MUST still detect FOS's own active Test Open/Save panel via AppKit so first-time users see the bar + permission banner
        XCTAssertEqual(monitor.activeDialog, ownTestDialog)
        XCTAssertEqual(delegate.appeared, [ownTestDialog])
        XCTAssertEqual(monitor.currentPollInterval ?? 0, 0.08, accuracy: 0.001)

        // Moving the own Test panel while untrusted still tracks geometry
        let movedOwnDialog = OpenSaveDialogInfo(
            pid: 9999,
            appBundleID: "net.lesir.fos",
            appName: "FOS",
            dialogKind: .open,
            frame: CGRect(x: 240, y: 260, width: 740, height: 480),
            windowNumber: 88,
            title: "FOS 测试打开对话框"
        )
        env.ownAppKitDialog = movedOwnDialog
        monitor.refreshNow()
        XCTAssertEqual(delegate.movedOrResized, [movedOwnDialog])
        XCTAssertEqual(env.detectDialogCallCount, 0)

        // Switching to another app while untrusted MUST immediately hide FOS's own Test panel!
        env.frontmostApp = textEdit
        env.isOwnApplicationActive = false
        env.simulateAppActivation(textEdit)
        XCTAssertEqual(delegate.disappeared, [movedOwnDialog])
        XCTAssertNil(monitor.activeDialog)
        XCTAssertEqual(monitor.currentPollInterval ?? 0, 0.25, accuracy: 0.001)
        XCTAssertEqual(env.detectDialogCallCount, 0)

        // Switching back to FOS brings the Test panel right back
        env.frontmostApp = fosApp
        env.isOwnApplicationActive = true
        env.simulateAppActivation(fosApp)
        XCTAssertEqual(monitor.activeDialog, movedOwnDialog)

        // Closing the own Test panel dismisses the bar and returns to idle poll cadence
        env.ownAppKitDialog = nil
        monitor.refreshNow()
        XCTAssertEqual(delegate.disappeared, [movedOwnDialog, movedOwnDialog])
        XCTAssertNil(monitor.activeDialog)
        XCTAssertEqual(monitor.currentPollInterval ?? 0, 0.25, accuracy: 0.001)

        monitor.stop()
    }

    @MainActor
    func testDialogMonitorPrefersOwnAppKitDialogWithoutMainThreadAXWalkWhenTrusted() {
        let env = MockDialogMonitoringEnvironment(ownPID: 9999)
        env.isAccessibilityTrusted = true

        let fosApp = RunningAppSnapshot(pid: 9999, bundleIdentifier: "net.lesir.fos", localizedName: "FOS")
        env.registerApp(fosApp)
        env.frontmostApp = fosApp
        env.isOwnApplicationActive = true

        let ownTestDialog = OpenSaveDialogInfo(
            pid: 9999,
            appBundleID: "net.lesir.fos",
            appName: "FOS",
            dialogKind: .open,
            frame: CGRect(x: 200, y: 260, width: 760, height: 480),
            windowNumber: 91,
            title: "FOS 测试打开对话框",
            isPowerboxPanel: true
        )
        env.ownAppKitDialog = ownTestDialog

        let monitor = DialogMonitor(environment: env)
        let delegate = RecordingDialogTrackingDelegate()
        monitor.delegate = delegate

        monitor.start()
        XCTAssertEqual(monitor.activeDialog, ownTestDialog)
        XCTAssertEqual(delegate.appeared, [ownTestDialog])
        // Must resolve in-process via detectOwnAppKitDialog() FIRST without walking ownPID AX tree!
        XCTAssertEqual(env.detectDialogCallCount, 0)

        monitor.stop()
    }

    // MARK: - Focus-Loss Auto-Hide, Re-Appearance, Occlusion & Idle CPU Regressions

    @MainActor
    func testOwnTestDialogHidesWhenAnotherAppBecomesFrontmostOrResignsActiveAndReappears() {
        let env = MockDialogMonitoringEnvironment(ownPID: 9999)
        let fosApp = RunningAppSnapshot(pid: 9999, bundleIdentifier: "net.lesir.fos", localizedName: "FOS")
        let chrome = RunningAppSnapshot(pid: 3001, bundleIdentifier: "com.google.Chrome", localizedName: "Chrome")
        let finder = RunningAppSnapshot(pid: 3002, bundleIdentifier: "com.apple.finder", localizedName: "Finder")

        let ownTestDialog = OpenSaveDialogInfo(
            pid: 9999,
            appBundleID: "net.lesir.fos",
            appName: "FOS",
            dialogKind: .open,
            frame: CGRect(x: 200, y: 240, width: 760, height: 480),
            windowNumber: 901,
            title: "FOS 测试打开对话框"
        )

        env.registerApp(fosApp)
        env.registerApp(chrome)
        env.registerApp(finder)
        env.frontmostApp = fosApp
        env.isOwnApplicationActive = true
        env.ownAppKitDialog = ownTestDialog

        let monitor = DialogMonitor(environment: env)
        let delegate = RecordingDialogTrackingDelegate()
        monitor.delegate = delegate

        monitor.start()
        XCTAssertEqual(monitor.activeDialog, ownTestDialog)
        XCTAssertEqual(delegate.appeared, [ownTestDialog])

        // 1. User switches to Chrome (own Test Open panel stays visible behind Chrome in AppKit!)
        //    FOS MUST immediately hide in 0ms on activation notification!
        env.frontmostApp = chrome
        env.isOwnApplicationActive = false
        env.simulateAppActivation(chrome)
        XCTAssertNil(monitor.activeDialog)
        XCTAssertEqual(delegate.disappeared, [ownTestDialog])

        // 2. User switches to Finder -> stays hidden
        env.frontmostApp = finder
        env.simulateAppActivation(finder)
        XCTAssertNil(monitor.activeDialog)
        XCTAssertEqual(delegate.disappeared.count, 1)

        // 3. User switches back to FOS Test Open dialog -> immediately reappears in 0ms!
        env.frontmostApp = fosApp
        env.isOwnApplicationActive = true
        env.simulateAppActivation(fosApp)
        XCTAssertEqual(monitor.activeDialog, ownTestDialog)
        XCTAssertEqual(delegate.appeared, [ownTestDialog, ownTestDialog])

        // 4. Even if NSApp.didResignActive fires before NSWorkspace.frontmostApplication updates,
        //    isOwnApplicationActive == false MUST immediately hide FOS!
        env.isOwnApplicationActive = false
        env.simulateOwnAppStateChanged()
        XCTAssertNil(monitor.activeDialog)
        XCTAssertEqual(delegate.disappeared.count, 2)

        // 5. NSApp.didBecomeActive fires again -> immediately reappears!
        env.isOwnApplicationActive = true
        env.simulateOwnAppStateChanged()
        XCTAssertEqual(monitor.activeDialog, ownTestDialog)
        XCTAssertEqual(delegate.appeared.count, 3)

        monitor.stop()
    }

    @MainActor
    func testOwnTestDialogHidesWhenPreferencesWindowBecomesKeyAndStaysWhenFloatingBarFocused() {
        let env = MockDialogMonitoringEnvironment(ownPID: 9999)
        let fosApp = RunningAppSnapshot(pid: 9999, bundleIdentifier: "net.lesir.fos", localizedName: "FOS")
        let ownTestDialog = OpenSaveDialogInfo(
            pid: 9999,
            appBundleID: "net.lesir.fos",
            appName: "FOS",
            dialogKind: .save,
            frame: CGRect(x: 200, y: 240, width: 760, height: 480),
            windowNumber: 902,
            title: "FOS 测试保存对话框"
        )

        env.registerApp(fosApp)
        env.frontmostApp = fosApp
        env.isOwnApplicationActive = true
        env.ownAppKitDialog = ownTestDialog

        let monitor = DialogMonitor(environment: env)
        let delegate = RecordingDialogTrackingDelegate()
        monitor.delegate = delegate

        monitor.start()
        XCTAssertEqual(monitor.activeDialog, ownTestDialog)

        // Clicking into FOSFloatingBarPanel keeps Test Save dialog active
        env.isOwnFloatingBarFocused = true
        env.isOwnNonDialogWindowFocused = false
        env.simulateOwnWindowFocusChanged()
        XCTAssertEqual(monitor.activeDialog, ownTestDialog)
        XCTAssertTrue(delegate.disappeared.isEmpty)

        // Opening FOSPreferencesWindow (becomes key) MUST immediately hide the floating bar!
        env.isOwnFloatingBarFocused = false
        env.isOwnNonDialogWindowFocused = true
        env.simulateOwnWindowFocusChanged()
        XCTAssertNil(monitor.activeDialog)
        XCTAssertEqual(delegate.disappeared, [ownTestDialog])

        // Closing Preferences & returning key focus to the Test Save panel reappears FOS!
        env.isOwnNonDialogWindowFocused = false
        env.simulateOwnWindowFocusChanged()
        XCTAssertEqual(monitor.activeDialog, ownTestDialog)
        XCTAssertEqual(delegate.appeared, [ownTestDialog, ownTestDialog])

        monitor.stop()
    }

    @MainActor
    func testForeignDialogHidesOnThirdAppSwitchAndReappearsOnReturn() {
        let env = MockDialogMonitoringEnvironment(ownPID: 9999)
        let textEdit = RunningAppSnapshot(pid: 5000, bundleIdentifier: "com.apple.TextEdit", localizedName: "TextEdit")
        let safari = RunningAppSnapshot(pid: 6000, bundleIdentifier: "com.apple.Safari", localizedName: "Safari")
        let finder = RunningAppSnapshot(pid: 6001, bundleIdentifier: "com.apple.finder", localizedName: "Finder")

        let textEditDialog = OpenSaveDialogInfo(
            pid: 5000,
            hostAppPID: 5000,
            appBundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            dialogKind: .open,
            frame: CGRect(x: 150, y: 260, width: 740, height: 480),
            windowNumber: 512,
            title: "打开",
            isPowerboxPanel: true
        )

        env.registerApp(textEdit)
        env.registerApp(safari)
        env.registerApp(finder)
        env.frontmostApp = textEdit
        env.dialogsByPID[5000] = textEditDialog

        let monitor = DialogMonitor(environment: env)
        let delegate = RecordingDialogTrackingDelegate()
        monitor.delegate = delegate

        monitor.start()
        XCTAssertEqual(monitor.activeDialog, textEditDialog)
        XCTAssertEqual(delegate.appeared, [textEditDialog])

        // User switches to Safari -> hides immediately on activation event
        env.frontmostApp = safari
        env.simulateAppActivation(safari)
        XCTAssertNil(monitor.activeDialog)
        XCTAssertEqual(delegate.disappeared, [textEditDialog])

        // User switches to Finder -> stays hidden
        env.frontmostApp = finder
        env.simulateAppActivation(finder)
        XCTAssertNil(monitor.activeDialog)
        XCTAssertEqual(delegate.disappeared.count, 1)

        // User switches back to TextEdit -> reappears immediately!
        env.frontmostApp = textEdit
        env.simulateAppActivation(textEdit)
        XCTAssertEqual(monitor.activeDialog, textEditDialog)
        XCTAssertEqual(delegate.appeared, [textEditDialog, textEditDialog])

        monitor.stop()
    }

    @MainActor
    func testForeignDialogStaysVisibleWhileFloatingBarFocusedUnlessHostHidesPreferencesOpensOrLeavesScreen() {
        let env = MockDialogMonitoringEnvironment(ownPID: 9999)
        let fosApp = RunningAppSnapshot(pid: 9999, bundleIdentifier: "net.lesir.fos", localizedName: "FOS")
        let textEdit = RunningAppSnapshot(pid: 5000, bundleIdentifier: "com.apple.TextEdit", localizedName: "TextEdit")

        let textEditDialog = OpenSaveDialogInfo(
            pid: 5000,
            hostAppPID: 5000,
            appBundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            dialogKind: .save,
            frame: CGRect(x: 120, y: 260, width: 720, height: 460),
            windowNumber: 615,
            title: "存储",
            isPowerboxPanel: true
        )

        env.registerApp(fosApp)
        env.registerApp(textEdit)
        env.frontmostApp = textEdit
        env.dialogsByPID[5000] = textEditDialog

        let monitor = DialogMonitor(environment: env)
        let delegate = RecordingDialogTrackingDelegate()
        monitor.delegate = delegate

        monitor.start()
        XCTAssertEqual(monitor.activeDialog, textEditDialog)

        // 1. Non-activating floating bar focus (`frontmost` stays TextEdit, `isOwnFloatingBarFocused == true`):
        //    MUST stay visible and enable background topmost-window fallback while typing!
        env.isOwnFloatingBarFocused = true
        env.simulateOwnWindowFocusChanged()
        XCTAssertEqual(monitor.activeDialog, textEditDialog)
        XCTAssertEqual(env.lastAllowBackgroundWindowFallback, true)
        XCTAssertTrue(delegate.disappeared.isEmpty)

        // 2. Activating floating bar focus (`frontmost` becomes ownPID, `isOwnFloatingBarFocused == true`):
        //    MUST stay visible while host is unhidden and on-screen!
        env.frontmostApp = fosApp
        env.isOwnApplicationActive = true
        env.simulateAppActivation(fosApp)
        XCTAssertEqual(monitor.activeDialog, textEditDialog)
        XCTAssertEqual(env.lastAllowBackgroundWindowFallback, true)
        XCTAssertTrue(delegate.disappeared.isEmpty)

        // 3. User opens FOSPreferencesWindow while FOS is frontmost (`isOwnFloatingBarFocused == false`):
        //    MUST immediately hide the floating bar!
        env.isOwnFloatingBarFocused = false
        env.isOwnNonDialogWindowFocused = true
        env.simulateOwnWindowFocusChanged()
        XCTAssertNil(monitor.activeDialog)
        XCTAssertEqual(delegate.disappeared, [textEditDialog])

        // Re-attach TextEdit dialog and focus floating bar again
        env.isOwnNonDialogWindowFocused = false
        env.frontmostApp = textEdit
        env.simulateAppActivation(textEdit)
        XCTAssertEqual(monitor.activeDialog, textEditDialog)

        env.frontmostApp = fosApp
        env.isOwnFloatingBarFocused = true
        env.simulateAppActivation(fosApp)
        XCTAssertEqual(monitor.activeDialog, textEditDialog)

        // 4. While floating bar is focused, host app hides (Cmd+H) -> MUST immediately hide!
        let hiddenTextEdit = RunningAppSnapshot(
            pid: 5000,
            bundleIdentifier: "com.apple.TextEdit",
            localizedName: "TextEdit",
            isHidden: true
        )
        env.registerApp(hiddenTextEdit)
        env.simulateAppHidden(hiddenTextEdit)
        XCTAssertNil(monitor.activeDialog)
        XCTAssertEqual(delegate.disappeared.count, 2)

        // Restore unhidden TextEdit, re-attach, focus floating bar
        env.registerApp(textEdit)
        env.isOwnFloatingBarFocused = false
        env.frontmostApp = textEdit
        env.simulateAppUnhidden(textEdit)
        XCTAssertEqual(monitor.activeDialog, textEditDialog)

        env.frontmostApp = fosApp
        env.isOwnFloatingBarFocused = true
        env.simulateAppActivation(fosApp)
        XCTAssertEqual(monitor.activeDialog, textEditDialog)

        // 5. While floating bar is focused, dialog window leaves active Space / becomes occluded -> MUST hide!
        env.dialogWindowOnScreen = false
        env.simulateSpaceChange()
        XCTAssertNil(monitor.activeDialog)
        XCTAssertEqual(delegate.disappeared.count, 3)

        monitor.stop()
    }

    func testDialogDetectorRejectsBuriedDialogWhenSameAppFocusesDifferentNormalWindow() {
        let detector = DialogDetector()

        let normalDocument = AXNodeSnapshot(
            role: "AXWindow",
            subrole: "AXStandardWindow",
            title: "Notes.txt",
            axFrame: CGRect(x: 80, y: 80, width: 1000, height: 700),
            pid: 5200
        )
        let buriedOpenPanel = AXNodeSnapshot(
            role: "AXWindow",
            subrole: "AXDialog",
            identifier: "open-panel",
            title: "打开",
            axFrame: CGRect(x: 160, y: 140, width: 760, height: 480),
            pid: 5200
        )
        let otherDocWithSaveSheet = AXNodeSnapshot(
            role: "AXWindow",
            subrole: "AXStandardWindow",
            title: "Draft.txt",
            axFrame: CGRect(x: 120, y: 120, width: 900, height: 640),
            pid: 5200,
            sheets: [
                AXNodeSnapshot(
                    role: "AXSheet",
                    subrole: "AXSheet",
                    identifier: "save-panel",
                    title: "存储",
                    axFrame: CGRect(x: 200, y: 180, width: 720, height: 460),
                    pid: 5200
                )
            ]
        )

        // 1. User clicked a normal document window -> buried open-panel & other window's save sheet MUST NOT match!
        let appWithNormalWindowFocused = AXNodeSnapshot(
            role: "AXApplication",
            pid: 5200,
            focusedWindow: normalDocument,
            mainWindow: normalDocument,
            windows: [normalDocument, buriedOpenPanel, otherDocWithSaveSheet]
        )
        XCTAssertNil(
            detector.detectDialog(
                inApp: appWithNormalWindowFocused,
                appPID: 5200,
                appBundleID: "com.apple.TextEdit",
                appName: "TextEdit",
                primaryScreenHeight: 1000
            )
        )

        // 2. User clicks back on the open-panel -> matches immediately!
        let appWithOpenFocused = AXNodeSnapshot(
            role: "AXApplication",
            pid: 5200,
            focusedWindow: buriedOpenPanel,
            mainWindow: normalDocument,
            windows: [buriedOpenPanel, normalDocument]
        )
        XCTAssertEqual(
            detector.detectDialog(
                inApp: appWithOpenFocused,
                appPID: 5200,
                appBundleID: "com.apple.TextEdit",
                appName: "TextEdit",
                primaryScreenHeight: 1000
            )?.info.dialogKind,
            .open
        )

        // 3. GoToWindow is focused on top of open-panel -> pass-through STILL finds open-panel!
        let goToWindow = AXNodeSnapshot(
            role: "AXWindow",
            subrole: "AXDialog",
            identifier: "GoToWindow",
            axFrame: CGRect(x: 300, y: 200, width: 420, height: 80),
            pid: 5200
        )
        let appWithGoToFocused = AXNodeSnapshot(
            role: "AXApplication",
            pid: 5200,
            focusedWindow: goToWindow,
            mainWindow: normalDocument,
            windows: [goToWindow, buriedOpenPanel, normalDocument]
        )
        XCTAssertEqual(
            detector.detectDialog(
                inApp: appWithGoToFocused,
                appPID: 5200,
                appBundleID: "com.apple.TextEdit",
                appName: "TextEdit",
                primaryScreenHeight: 1000
            )?.info.dialogKind,
            .open
        )

        // 4. FOSPreferencesWindow focused while FOSTestOpenPanel sits behind it -> MUST return nil!
        let fosPrefs = AXNodeSnapshot(
            role: "AXWindow",
            subrole: "AXStandardWindow",
            identifier: "FOSPreferencesWindow",
            axFrame: CGRect(x: 200, y: 200, width: 520, height: 560),
            pid: 9000
        )
        let fosTestOpen = AXNodeSnapshot(
            role: "AXWindow",
            subrole: "AXDialog",
            identifier: "FOSTestOpenPanel",
            axFrame: CGRect(x: 150, y: 150, width: 760, height: 480),
            pid: 9000
        )
        let fosWithPrefsFocused = AXNodeSnapshot(
            role: "AXApplication",
            pid: 9000,
            focusedWindow: fosPrefs,
            mainWindow: fosPrefs,
            windows: [fosPrefs, fosTestOpen]
        )
        XCTAssertNil(
            detector.detectDialog(
                inApp: fosWithPrefsFocused,
                appPID: 9000,
                appBundleID: "net.lesir.fos",
                appName: "FOS",
                primaryScreenHeight: 1000
            )
        )

        // 5. Floating bar holds key focus (`focusedWindow == nil`, `allowBackgroundWindowFallback == true`):
        //    - When open-panel is topmost in `windows` above `mainWindow` -> STILL matches!
        //    - When `normalDocument` is topmost in `windows` burying `open-panel` -> returns nil!
        let appFloatingBarTopmostDialog = AXNodeSnapshot(
            role: "AXApplication",
            pid: 5200,
            focusedWindow: nil,
            mainWindow: normalDocument,
            windows: [buriedOpenPanel, normalDocument]
        )
        XCTAssertEqual(
            detector.detectDialog(
                inApp: appFloatingBarTopmostDialog,
                appPID: 5200,
                appBundleID: "com.apple.TextEdit",
                appName: "TextEdit",
                primaryScreenHeight: 1000,
                allowBackgroundWindowFallback: true
            )?.info.dialogKind,
            .open
        )

        let appFloatingBarBuriedDialog = AXNodeSnapshot(
            role: "AXApplication",
            pid: 5200,
            focusedWindow: nil,
            mainWindow: normalDocument,
            windows: [normalDocument, buriedOpenPanel]
        )
        XCTAssertNil(
            detector.detectDialog(
                inApp: appFloatingBarBuriedDialog,
                appPID: 5200,
                appBundleID: "com.apple.TextEdit",
                appName: "TextEdit",
                primaryScreenHeight: 1000,
                allowBackgroundWindowFallback: true
            )
        )
    }

    @MainActor
    func testForeignDialogHidesWhenHostHidesMiniaturizesOrSwitchesSpaceAndReappears() {
        let env = MockDialogMonitoringEnvironment(ownPID: 9999)
        let hostApp = RunningAppSnapshot(pid: 5300, bundleIdentifier: "com.apple.Preview", localizedName: "Preview")
        let dialog = OpenSaveDialogInfo(
            pid: 5300,
            hostAppPID: 5300,
            appBundleID: "com.apple.Preview",
            appName: "Preview",
            dialogKind: .open,
            frame: CGRect(x: 160, y: 260, width: 760, height: 480),
            windowNumber: 730,
            title: "打开"
        )

        env.registerApp(hostApp)
        env.frontmostApp = hostApp
        env.dialogsByPID[5300] = dialog

        let monitor = DialogMonitor(environment: env)
        let delegate = RecordingDialogTrackingDelegate()
        monitor.delegate = delegate

        monitor.start()
        XCTAssertEqual(monitor.activeDialog, dialog)

        // 1. Host app hides -> immediately disappears
        let hiddenHost = RunningAppSnapshot(
            pid: 5300,
            bundleIdentifier: "com.apple.Preview",
            localizedName: "Preview",
            isHidden: true
        )
        env.registerApp(hiddenHost)
        env.frontmostApp = hiddenHost
        env.simulateAppHidden(hiddenHost)
        XCTAssertNil(monitor.activeDialog)
        XCTAssertEqual(delegate.disappeared, [dialog])

        // 2. Host app unhides -> immediately reappears
        env.registerApp(hostApp)
        env.frontmostApp = hostApp
        env.simulateAppUnhidden(hostApp)
        XCTAssertEqual(monitor.activeDialog, dialog)
        XCTAssertEqual(delegate.appeared, [dialog, dialog])

        // 3. User swipes to another Space (dialog no longer in `.optionOnScreenOnly`) -> immediately disappears
        env.dialogWindowOnScreen = false
        env.simulateSpaceChange()
        XCTAssertNil(monitor.activeDialog)
        XCTAssertEqual(delegate.disappeared.count, 2)

        // 4. User swipes back to original Space -> immediately reappears
        env.dialogWindowOnScreen = true
        env.simulateSpaceChange()
        XCTAssertEqual(monitor.activeDialog, dialog)
        XCTAssertEqual(delegate.appeared.count, 3)

        // 5. User miniaturizes dialog or clicks a different normal window -> AX event triggers refresh -> disappears
        env.dialogsByPID[5300] = nil
        env.simulateAXEvent()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        XCTAssertNil(monitor.activeDialog)
        XCTAssertEqual(delegate.disappeared.count, 3)

        // 6. Dialog deminiaturizes / regains focus -> AX event -> reappears!
        env.dialogsByPID[5300] = dialog
        env.simulateAXEvent()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        XCTAssertEqual(monitor.activeDialog, dialog)
        XCTAssertEqual(delegate.appeared.count, 4)

        monitor.stop()
    }

    func testCGWindowListOnScreenAndOcclusionVerification() {
        let dialogFrame = CGRect(x: 200, y: 150, width: 760, height: 480)
        let ownPID: pid_t = 9999
        let hostPID: pid_t = 5000

        func makeWin(
            number: UInt32,
            pid: pid_t,
            bounds: CGRect,
            layer: Int = 0,
            alpha: Double = 1.0,
            ownerName: String = "App"
        ) -> [String: Any] {
            [
                kCGWindowNumber as String: NSNumber(value: number),
                kCGWindowOwnerPID as String: NSNumber(value: pid),
                kCGWindowBounds as String: bounds.dictionaryRepresentation,
                kCGWindowLayer as String: NSNumber(value: layer),
                kCGWindowAlpha as String: NSNumber(value: alpha),
                kCGWindowOwnerName as String: ownerName
            ]
        }

        let dialogWin = makeWin(number: 501, pid: hostPID, bounds: dialogFrame, layer: 0, ownerName: "TextEdit")
        let menuBarWin = makeWin(number: 1, pid: 100, bounds: CGRect(x: 0, y: 0, width: 1728, height: 1117), layer: 24, ownerName: "Window Server")
        let fosBarWin = makeWin(number: 2, pid: ownPID, bounds: CGRect(x: 190, y: 140, width: 780, height: 500), layer: 9, ownerName: "FOS")
        let powerboxWin = makeWin(number: 3, pid: 7777, bounds: dialogFrame, layer: 0, ownerName: "openAndSavePanelService (TextEdit)")
        let goToWin = makeWin(number: 4, pid: hostPID, bounds: CGRect(x: 370, y: 200, width: 420, height: 80), layer: 0, ownerName: "TextEdit")
        let coveringNormalWin = makeWin(number: 5, pid: hostPID, bounds: CGRect(x: 100, y: 100, width: 1000, height: 700), layer: 0, ownerName: "TextEdit")

        // 1. Topmost dialog with only menu bar, FOS floating bar, Powerbox XPC surface, and small GoToWindow in front -> visible!
        XCTAssertTrue(
            AccessibilityHelper.isWindowVisibleOnScreen(
                in: [menuBarWin, fosBarWin, powerboxWin, goToWin, dialogWin],
                windowNumber: 501,
                ownerPID: hostPID,
                hostAppPID: hostPID,
                axFrame: dialogFrame,
                ownPID: ownPID
            )
        )

        // 2. Dialog missing from `.optionOnScreenOnly` (different Space / hidden / minimized) -> NOT visible!
        XCTAssertFalse(
            AccessibilityHelper.isWindowVisibleOnScreen(
                in: [menuBarWin, fosBarWin],
                windowNumber: 501,
                ownerPID: hostPID,
                hostAppPID: hostPID,
                axFrame: dialogFrame,
                ownPID: ownPID
            )
        )

        // 3. Dialog completely occluded behind another normal opaque window -> NOT visible!
        XCTAssertFalse(
            AccessibilityHelper.isWindowVisibleOnScreen(
                in: [menuBarWin, coveringNormalWin, dialogWin],
                windowNumber: 501,
                ownerPID: hostPID,
                hostAppPID: hostPID,
                axFrame: dialogFrame,
                ownPID: ownPID
            )
        )

        // 4. Normal window BEHIND dialog does NOT occlude dialog -> visible!
        XCTAssertTrue(
            AccessibilityHelper.isWindowVisibleOnScreen(
                in: [menuBarWin, dialogWin, coveringNormalWin],
                windowNumber: 501,
                ownerPID: hostPID,
                hostAppPID: hostPID,
                axFrame: dialogFrame,
                ownPID: ownPID
            )
        )
    }

    @MainActor
    func testIdleDialogMonitorUsesLowFrequencySafetyNetInsteadOf250msPolling() {
        let env = MockDialogMonitoringEnvironment(ownPID: 9999)
        let chrome = RunningAppSnapshot(pid: 4001, bundleIdentifier: "com.google.Chrome", localizedName: "Chrome")
        env.registerApp(chrome)
        env.frontmostApp = chrome

        // Default DialogMonitor MUST use low-frequency idle safety-net (>= 1.5s), never 250ms busy polling!
        let monitor = DialogMonitor(environment: env)
        XCTAssertGreaterThanOrEqual(monitor.idlePollInterval, 1.5)
        XCTAssertEqual(monitor.idlePollInterval, DialogMonitor.defaultIdlePollInterval, accuracy: 0.001)
        XCTAssertEqual(monitor.activePollInterval, DialogMonitor.defaultActivePollInterval, accuracy: 0.001)

        monitor.start()
        XCTAssertNil(monitor.activeDialog)
        XCTAssertEqual(monitor.currentPollInterval ?? 0, monitor.idlePollInterval, accuracy: 0.001)

        let callsAfterStart = env.detectDialogCallCount
        // Wait 400ms on the main run loop: old 250ms polling would have fired 1-2 extra times;
        // new 2.0s event-driven idle monitor MUST perform ZERO extra polls in 400ms!
        RunLoop.main.run(until: Date().addingTimeInterval(0.40))
        XCTAssertEqual(env.detectDialogCallCount, callsAfterStart)

        // Once a dialog appears (via event), active tracking cadence activates immediately
        let chromeDialog = OpenSaveDialogInfo(
            pid: 4001,
            hostAppPID: 4001,
            appBundleID: "com.google.Chrome",
            appName: "Chrome",
            dialogKind: .open,
            frame: CGRect(x: 200, y: 260, width: 760, height: 480),
            windowNumber: 801
        )
        env.dialogsByPID[4001] = chromeDialog
        env.simulateAXEvent()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        XCTAssertEqual(monitor.activeDialog, chromeDialog)
        XCTAssertEqual(monitor.currentPollInterval ?? 0, monitor.activePollInterval, accuracy: 0.001)

        // When dialog disappears, monitor immediately returns to low-frequency idle cadence
        env.dialogsByPID[4001] = nil
        env.simulateAXEvent()
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
        XCTAssertNil(monitor.activeDialog)
        XCTAssertEqual(monitor.currentPollInterval ?? 0, monitor.idlePollInterval, accuracy: 0.001)

        monitor.stop()
        XCTAssertNil(monitor.currentPollInterval)
    }

    @MainActor
    func testFloatingBarPanelWindowLevelAndSpaceBehavior() {
        _ = NSApplication.shared
        let panel = FloatingBarPanel()
        defer { panel.orderOut(nil) }

        XCTAssertEqual(panel.level, FloatingBarPanel.preferredWindowLevel)
        XCTAssertEqual(panel.level.rawValue, NSWindow.Level.modalPanel.rawValue + 1)
        XCTAssertGreaterThan(panel.level.rawValue, NSWindow.Level.normal.rawValue)
        XCTAssertGreaterThan(panel.level.rawValue, NSWindow.Level.modalPanel.rawValue)
        XCTAssertLessThan(panel.level.rawValue, NSWindow.Level.statusBar.rawValue)
        XCTAssertTrue(panel.collectionBehavior.contains(.moveToActiveSpace))
        XCTAssertFalse(panel.collectionBehavior.contains(.canJoinAllSpaces))
        XCTAssertTrue(panel.collectionBehavior.contains(.fullScreenAuxiliary))
    }

    @MainActor
    func testLiveHostAppActivatorRelinquishesFloatingBarKeyFocusInExactOrder() {
        _ = NSApplication.shared

        final class SpyPanel: NSPanel {
            var events: [String] = []

            override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
                events.append(responder == nil ? "makeFirstResponder(nil)" : "makeFirstResponder(nonNil)")
                return super.makeFirstResponder(responder)
            }

            override func orderOut(_ sender: Any?) {
                events.append("orderOut")
            }

            override func orderFrontRegardless() {
                events.append("orderFrontRegardless")
            }
        }

        let floatingBar = SpyPanel(
            contentRect: CGRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        floatingBar.identifier = NSUserInterfaceItemIdentifier("FOSFloatingBarPanel")
        XCTAssertTrue(LiveHostAppActivator.relinquishFloatingBarKeyFocus(floatingBar))
        XCTAssertEqual(
            floatingBar.events,
            ["makeFirstResponder(nil)", "orderOut", "orderFrontRegardless"]
        )

        // Non-floating-bar windows (e.g. Preferences) must not be touched
        let prefsWindow = SpyPanel(
            contentRect: CGRect(x: 0, y: 0, width: 400, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        prefsWindow.identifier = NSUserInterfaceItemIdentifier("FOSPreferencesWindow")
        XCTAssertFalse(LiveHostAppActivator.relinquishFloatingBarKeyFocus(prefsWindow))
        XCTAssertTrue(prefsWindow.events.isEmpty)
    }

    // MARK: - DialogNavigator: Path Normalization

    func testPathNormalizationForDirectoriesFilesUnicodeAndErrors() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("fos-nav-test-\(UUID().uuidString)", isDirectory: true)
        let unicodeDir = tempRoot.appendingPathComponent("测试 目录/Sub Folder", isDirectory: true)
        let regularFile = unicodeDir.appendingPathComponent("sample.txt", isDirectory: false)
        try fm.createDirectory(at: unicodeDir, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: regularFile)
        defer { try? fm.removeItem(at: tempRoot) }

        // 1. Root directory preserves single "/"
        let rootTarget = try DialogNavigator.normalizeNavigationTarget(URL(fileURLWithPath: "/"))
        XCTAssertEqual(rootTarget.formattedPath, "/")

        // 2. Directory with spaces & Chinese characters gets single trailing "/"
        let dirTarget = try DialogNavigator.normalizeNavigationTarget(unicodeDir)
        XCTAssertTrue(dirTarget.formattedPath.hasSuffix("/测试 目录/Sub Folder/"))
        XCTAssertFalse(dirTarget.formattedPath.hasSuffix("//"))

        // 3. Regular file URL resolves to its parent directory with trailing "/"
        let fileTarget = try DialogNavigator.normalizeNavigationTarget(regularFile)
        XCTAssertEqual(fileTarget.formattedPath, dirTarget.formattedPath)

        // 4. Multiple trailing slashes collapse cleanly
        XCTAssertEqual(DialogNavigator.formatGoToPath("/Users/lesir/code/fos///"), "/Users/lesir/code/fos/")
        XCTAssertEqual(DialogNavigator.formatGoToPath("/"), "/")

        // 5. Non-existent directory throws directoryDoesNotExist
        let missingURL = tempRoot.appendingPathComponent("does-not-exist", isDirectory: true)
        XCTAssertThrowsError(try DialogNavigator.normalizeNavigationTarget(missingURL)) { error in
            guard case DialogNavigationError.directoryDoesNotExist = error else {
                return XCTFail("Expected directoryDoesNotExist, got \(error)")
            }
        }

        // 6. Non-file URL throws invalidDirectory
        let remoteURL = URL(string: "https://example.com/folder")!
        XCTAssertThrowsError(try DialogNavigator.normalizeNavigationTarget(remoteURL)) { error in
            guard case DialogNavigationError.invalidDirectory = error else {
                return XCTFail("Expected invalidDirectory, got \(error)")
            }
        }
    }

    // MARK: - AppKitPasteboardController Snapshot, Transient Markers & Guarded Restore

    @MainActor
    func testAppKitPasteboardSnapshotTransientWriteAndGuardedRestore() {
        let pbName = NSPasteboard.Name("net.lesir.fos.tests.\(UUID().uuidString)")
        let rawPB = NSPasteboard(name: pbName)
        defer { rawPB.releaseGlobally() }

        let controller = AppKitPasteboardController(pasteboardName: pbName)

        // Seed multi-item, multi-type clipboard content
        let customType = NSPasteboard.PasteboardType("net.lesir.fos.test.binary")
        let binaryPayload = Data([0xDE, 0xAD, 0xBE, 0xEF])

        rawPB.clearContents()
        let item1 = NSPasteboardItem()
        item1.setString("原始剪贴板文本", forType: .string)
        item1.setData(binaryPayload, forType: customType)
        let item2 = NSPasteboardItem()
        item2.setString("second item", forType: .string)
        XCTAssertTrue(rawPB.writeObjects([item1, item2]))

        let snapshot = controller.snapshot()
        XCTAssertEqual(snapshot.items.count, 2)

        // Write transient navigation path
        let writtenCount = controller.writeTransientString("/Users/lesir/code/fos/")
        XCTAssertEqual(rawPB.string(forType: .string), "/Users/lesir/code/fos/")
        let writtenTypes = Set((rawPB.pasteboardItems?.first?.types ?? []).map(\.rawValue))
        XCTAssertTrue(writtenTypes.contains(PasteboardTransientMarkers.transientTypeRawValue))
        XCTAssertTrue(writtenTypes.contains(PasteboardTransientMarkers.autoGeneratedTypeRawValue))
        XCTAssertTrue(writtenTypes.contains(PasteboardTransientMarkers.concealedTypeRawValue))

        // Restore succeeds when changeCount matches
        XCTAssertTrue(controller.restore(snapshot, expectedChangeCount: writtenCount))
        let restoredItems = rawPB.pasteboardItems ?? []
        XCTAssertEqual(restoredItems.count, 2)
        XCTAssertEqual(restoredItems[0].string(forType: .string), "原始剪贴板文本")
        XCTAssertEqual(restoredItems[0].data(forType: customType), binaryPayload)
        XCTAssertEqual(restoredItems[1].string(forType: .string), "second item")

        // If external writer changes clipboard before restore, restore MUST skip and preserve new clipboard
        let secondWriteCount = controller.writeTransientString("/tmp/")
        rawPB.clearContents()
        rawPB.setString("User copied something new", forType: .string)

        XCTAssertFalse(controller.restore(snapshot, expectedChangeCount: secondWriteCount))
        XCTAssertEqual(rawPB.string(forType: .string), "User copied something new")
    }

    // MARK: - DialogNavigator Full State Machine Tests (No Global HID Events)

    func testDialogNavigatorHappyPathSequenceAndClipboardRestore() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let keyPoster = RecordingKeyPoster()
        let pasteboard = MockPasteboardController(initialString: "Keep Me")
        let inspector = MockGoToUIInspector(
            // Initial check -> closed; 1st poll after Cmd+Shift+G -> open; 1st poll after Return -> closed
            states: [.closed, .open(hasPathField: true), .closed]
        )
        let activator = MockHostAppActivator(succeeds: true)
        let sleeper = RecordingSleeper()

        let navigator = DialogNavigator(
            trustChecker: { true },
            keyPoster: keyPoster,
            pasteboard: pasteboard,
            goToInspector: inspector,
            hostActivator: activator,
            sleeper: sleeper
        )

        let dialog = makeSampleDialog(hostPID: 5050, isPowerbox: true)
        try await navigator.navigate(dialog: dialog, to: dir)

        let activatedPIDs = await activator.activatedPIDs
        XCTAssertEqual(activatedPIDs, [5050])
        XCTAssertEqual(inspector.raiseCalls, 1)
        XCTAssertEqual(inspector.focusCalls, 1)

        // Exact key chord sequence: Cmd+Shift+G -> Cmd+A -> Cmd+V -> Return
        XCTAssertEqual(
            keyPoster.postedChords,
            [.goToFolder, .selectAll, .paste, .confirmReturn]
        )

        // Pasteboard received trailing-slash path and restored original content
        let pbState = pasteboard.stateSummary()
        XCTAssertEqual(pbState.lastWrittenString, DialogNavigator.formatGoToPath(dir.path(percentEncoded: false)))
        XCTAssertEqual(pbState.currentString, "Keep Me")
        XCTAssertEqual(pbState.restoreCalls, 1)
        XCTAssertTrue(pbState.lastRestoreSucceeded == true)

        // Verified timing milestones recorded: 40ms activate, 110ms sync, 150ms pasteboard restore
        XCTAssertTrue(sleeper.recordedDurations.contains(.milliseconds(40)))
        XCTAssertTrue(sleeper.recordedDurations.contains(.milliseconds(110)))
        XCTAssertTrue(sleeper.recordedDurations.contains(.milliseconds(150)))
    }

    func testDialogNavigatorSkipsCmdShiftGWhenGoToWindowAlreadyOpen() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let keyPoster = RecordingKeyPoster()
        let pasteboard = MockPasteboardController(initialString: "Original")
        let inspector = MockGoToUIInspector(states: [.open(hasPathField: true), .closed])

        let navigator = DialogNavigator(
            trustChecker: { true },
            keyPoster: keyPoster,
            pasteboard: pasteboard,
            goToInspector: inspector,
            hostActivator: MockHostAppActivator(succeeds: true),
            sleeper: RecordingSleeper()
        )

        try await navigator.navigate(dialog: makeSampleDialog(hostPID: 5051, isPowerbox: true), to: dir)

        // Must NOT post Cmd+Shift+G since GoToWindow was already open
        XCTAssertEqual(keyPoster.postedChords, [.selectAll, .paste, .confirmReturn])
        let pbState = pasteboard.stateSummary()
        XCTAssertEqual(pbState.currentString, "Original")
    }

    func testDialogNavigatorRetriesSecondReturnWhenAutocompleteConsumesFirstReturn() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let keyPoster = RecordingKeyPoster()
        let pasteboard = MockPasteboardController(initialString: "Keep")
        // Initial closed -> opens after Cmd+Shift+G -> stays open through all 10 polls (250ms/25ms) -> closes after 2nd Return
        let states: [GoToUIState] = [.closed, .open(hasPathField: true)]
            + Array(repeating: .open(hasPathField: true), count: 10)
            + [.closed]
        let inspector = MockGoToUIInspector(states: states)

        let navigator = DialogNavigator(
            trustChecker: { true },
            keyPoster: keyPoster,
            pasteboard: pasteboard,
            goToInspector: inspector,
            hostActivator: MockHostAppActivator(succeeds: true),
            sleeper: RecordingSleeper()
        )

        try await navigator.navigate(dialog: makeSampleDialog(hostPID: 5052, isPowerbox: true), to: dir)

        XCTAssertEqual(
            keyPoster.postedChords,
            [.goToFolder, .selectAll, .paste, .confirmReturn, .confirmReturn]
        )
        let pbState = pasteboard.stateSummary()
        XCTAssertEqual(pbState.currentString, "Keep")
    }

    func testDialogNavigatorSendsEscapeAndThrowsWhenGoToWindowRemainsStuck() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let keyPoster = RecordingKeyPoster()
        let pasteboard = MockPasteboardController(initialString: "MustRestore")
        // Opens immediately and NEVER closes even after second Return
        let inspector = MockGoToUIInspector(states: [.open(hasPathField: true)], fallbackState: .open(hasPathField: true))

        let navigator = DialogNavigator(
            trustChecker: { true },
            keyPoster: keyPoster,
            pasteboard: pasteboard,
            goToInspector: inspector,
            hostActivator: MockHostAppActivator(succeeds: true),
            sleeper: RecordingSleeper()
        )

        do {
            try await navigator.navigate(dialog: makeSampleDialog(hostPID: 5053, isPowerbox: true), to: dir)
            XCTFail("Expected confirmationFailed error")
        } catch let error as DialogNavigationError {
            guard case .confirmationFailed = error else {
                return XCTFail("Unexpected DialogNavigationError: \(error)")
            }
        }

        // Must send two Returns followed by Escape to clean up stuck modal sheet
        XCTAssertEqual(
            keyPoster.postedChords,
            [.selectAll, .paste, .confirmReturn, .confirmReturn, .escape]
        )
        // Must STILL restore clipboard on error!
        let pbState = pasteboard.stateSummary()
        XCTAssertEqual(pbState.currentString, "MustRestore")
    }

    func testDialogNavigatorPowerboxAXUnavailableUses200msFallback() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let keyPoster = RecordingKeyPoster()
        let pasteboard = MockPasteboardController(initialString: "Saved")
        let inspector = MockGoToUIInspector(states: [.axUnavailable], fallbackState: .axUnavailable)
        let sleeper = RecordingSleeper()

        let navigator = DialogNavigator(
            trustChecker: { true },
            keyPoster: keyPoster,
            pasteboard: pasteboard,
            goToInspector: inspector,
            hostActivator: MockHostAppActivator(succeeds: true),
            sleeper: sleeper
        )

        try await navigator.navigate(dialog: makeSampleDialog(hostPID: 5054, isPowerbox: true), to: dir)

        XCTAssertTrue(sleeper.recordedDurations.contains(.milliseconds(200)))
        XCTAssertEqual(keyPoster.postedChords, [.goToFolder, .selectAll, .paste, .confirmReturn])
        let pbState = pasteboard.stateSummary()
        XCTAssertEqual(pbState.currentString, "Saved")
    }

    func testDialogNavigatorErrorGuardsPermissionHostTerminatedAndMissingGoToSheet() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Accessibility denied
        let untrustedNav = DialogNavigator(
            trustChecker: { false },
            keyPoster: RecordingKeyPoster(),
            pasteboard: MockPasteboardController(initialString: "X"),
            goToInspector: MockGoToUIInspector(states: []),
            hostActivator: MockHostAppActivator(succeeds: true),
            sleeper: RecordingSleeper()
        )
        do {
            try await untrustedNav.navigate(dialog: makeSampleDialog(hostPID: 100, isPowerbox: false), to: dir)
            XCTFail("Expected accessibilityPermissionDenied")
        } catch let error as DialogNavigationError {
            XCTAssertEqual(error, .accessibilityPermissionDenied)
        }

        // 2. Host app terminated
        let deadHostNav = DialogNavigator(
            trustChecker: { true },
            keyPoster: RecordingKeyPoster(),
            pasteboard: MockPasteboardController(initialString: "X"),
            goToInspector: MockGoToUIInspector(states: []),
            hostActivator: MockHostAppActivator(succeeds: false),
            sleeper: RecordingSleeper()
        )
        do {
            try await deadHostNav.navigate(dialog: makeSampleDialog(hostPID: 100, isPowerbox: false), to: dir)
            XCTFail("Expected dialogNoLongerActive")
        } catch let error as DialogNavigationError {
            XCTAssertEqual(error, .dialogNoLongerActive)
        }

        // 3. Non-Powerbox dialog where GoTo sheet never appears -> goToSheetDidNotAppear & clipboard untouched
        let pb = MockPasteboardController(initialString: "Untouched")
        let missingSheetNav = DialogNavigator(
            trustChecker: { true },
            keyPoster: RecordingKeyPoster(),
            pasteboard: pb,
            goToInspector: MockGoToUIInspector(states: [.closed], fallbackState: .closed),
            hostActivator: MockHostAppActivator(succeeds: true),
            sleeper: RecordingSleeper()
        )
        do {
            try await missingSheetNav.navigate(dialog: makeSampleDialog(hostPID: 100, isPowerbox: false), to: dir)
            XCTFail("Expected goToSheetDidNotAppear")
        } catch let error as DialogNavigationError {
            XCTAssertEqual(error, .goToSheetDidNotAppear)
        }
        let pbState = pb.stateSummary()
        XCTAssertNil(pbState.lastWrittenString)
        XCTAssertEqual(pbState.currentString, "Untouched")
    }

    func testDialogNavigatorSkipsClipboardRestoreWhenExternalCopyOccursMidNavigation() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pasteboard = MockPasteboardController(initialString: "OldClipboard")
        let keyPoster = RecordingKeyPoster(onPost: { chord in
            if chord == .confirmReturn {
                // Simulate user/app copying new content right after paste/Return
                pasteboard.simulateExternalCopy("FreshExternalCopy")
            }
        })
        let inspector = MockGoToUIInspector(states: [.closed, .open(hasPathField: true), .closed])

        let navigator = DialogNavigator(
            trustChecker: { true },
            keyPoster: keyPoster,
            pasteboard: pasteboard,
            goToInspector: inspector,
            hostActivator: MockHostAppActivator(succeeds: true),
            sleeper: RecordingSleeper()
        )

        try await navigator.navigate(dialog: makeSampleDialog(hostPID: 5055, isPowerbox: true), to: dir)

        let pbState = pasteboard.stateSummary()
        XCTAssertEqual(pbState.restoreCalls, 1)
        XCTAssertEqual(pbState.lastRestoreSucceeded, false)
        XCTAssertEqual(pbState.currentString, "FreshExternalCopy")
    }

    func testDialogNavigatorReassertsFrontmostHostWhenFocusStolenMidSleep() async throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let activator = MockHostAppActivator(succeeds: true)
        let sleeper = RecordingSleeper { duration in
            // Simulate external focus restore (e.g. background AXPress caller) stealing frontmost focus during 110ms sync sleep
            if duration == .milliseconds(110) {
                Task { @MainActor in
                    activator.simulateFocusLost()
                }
            }
        }
        let keyPoster = RecordingKeyPoster()
        let pasteboard = MockPasteboardController(initialString: "Keep")
        let inspector = MockGoToUIInspector(
            states: [.closed, .open(hasPathField: true), .closed],
            allowsDirectSetValue: true
        )

        let navigator = DialogNavigator(
            trustChecker: { true },
            keyPoster: keyPoster,
            pasteboard: pasteboard,
            goToInspector: inspector,
            hostActivator: activator,
            sleeper: sleeper
        )

        try await navigator.navigate(dialog: makeSampleDialog(hostPID: 6060, isPowerbox: true), to: dir)

        // Yield once so any scheduled Task completes, and verify host was re-activated before Return!
        let activatedPIDs = await activator.activatedPIDs
        XCTAssertEqual(activatedPIDs, [6060, 6060])
        XCTAssertEqual(keyPoster.postedChords, [.goToFolder, .confirmReturn])
    }

    // MARK: - Helpers

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fos-dialog-nav-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeSampleDialog(hostPID: pid_t, isPowerbox: Bool) -> OpenSaveDialogInfo {
        OpenSaveDialogInfo(
            pid: hostPID,
            hostAppPID: isPowerbox ? hostPID : nil,
            appBundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            dialogKind: .open,
            frame: CGRect(x: 100, y: 200, width: 760, height: 480),
            windowNumber: 123,
            title: "打开",
            isSheet: false,
            isPowerboxPanel: isPowerbox
        )
    }
}

// MARK: - Test Doubles

@MainActor
private final class RecordingDialogTrackingDelegate: DialogTrackingDelegate {
    var appeared: [OpenSaveDialogInfo] = []
    var movedOrResized: [OpenSaveDialogInfo] = []
    var disappeared: [OpenSaveDialogInfo] = []

    func dialogTracker(_ tracker: any DialogTracking, dialogDidAppear info: OpenSaveDialogInfo) {
        appeared.append(info)
    }

    func dialogTracker(_ tracker: any DialogTracking, dialogDidMoveOrResize info: OpenSaveDialogInfo) {
        movedOrResized.append(info)
    }

    func dialogTracker(_ tracker: any DialogTracking, dialogDidDisappear info: OpenSaveDialogInfo) {
        disappeared.append(info)
    }
}

@MainActor
private final class MockDialogMonitoringEnvironment: DialogMonitoringEnvironment {
    let ownPID: pid_t
    var isAccessibilityTrusted: Bool = true
    var isOwnApplicationActive: Bool = true
    var isOwnFloatingBarFocused: Bool = false
    var isOwnNonDialogWindowFocused: Bool = false
    var screenLocked: Bool = false
    var dialogWindowOnScreen: Bool = true
    var frontmostApp: RunningAppSnapshot?
    var registeredApps: [pid_t: RunningAppSnapshot] = [:]
    var dialogsByPID: [pid_t: OpenSaveDialogInfo] = [:]
    var ownAppKitDialog: OpenSaveDialogInfo?
    var detectDialogCallCount: Int = 0
    var idleSafetyTickCount: Int = 0
    var lastAllowBackgroundWindowFallback: Bool?
    var updateAXObserversCallCount: Int = 0
    var stopAXObserversCallCount: Int = 0
    var invalidateCacheCallCount: Int = 0

    private var environmentEventCallback: (@MainActor (DialogEnvironmentEvent) -> Void)?
    private var axEventCallback: (@MainActor () -> Void)?

    init(ownPID: pid_t) {
        self.ownPID = ownPID
    }

    func registerApp(_ app: RunningAppSnapshot) {
        registeredApps[app.pid] = app
    }

    func requestAccessibilityPermission() -> Bool { isAccessibilityTrusted }
    func openAccessibilitySettings() -> Bool { true }
    func isScreenLocked() -> Bool { screenLocked }
    func frontmostApplication() -> RunningAppSnapshot? { frontmostApp }
    func applicationInfo(for pid: pid_t) -> RunningAppSnapshot? { registeredApps[pid] }

    func detectDialog(
        in app: RunningAppSnapshot,
        allowBackgroundWindowFallback: Bool,
        isIdleSafetyTick: Bool
    ) -> (info: OpenSaveDialogInfo, axElement: AXUIElement?)? {
        detectDialogCallCount += 1
        lastAllowBackgroundWindowFallback = allowBackgroundWindowFallback
        if isIdleSafetyTick {
            idleSafetyTickCount += 1
        }
        guard !app.isHidden else { return nil }
        guard let dialog = dialogsByPID[app.pid] else { return nil }
        return (dialog, nil)
    }

    func detectOwnAppKitDialog() -> OpenSaveDialogInfo? {
        guard isOwnApplicationActive, !isOwnNonDialogWindowFocused else { return nil }
        return ownAppKitDialog
    }

    func isDialogWindowOnScreen(_ dialog: OpenSaveDialogInfo) -> Bool {
        dialogWindowOnScreen
    }

    func invalidateIdleInspectionCache() {
        invalidateCacheCallCount += 1
    }

    func startWorkspaceObserver(onEvent: @escaping @MainActor (DialogEnvironmentEvent) -> Void) {
        environmentEventCallback = onEvent
    }

    func stopWorkspaceObserver() {
        environmentEventCallback = nil
    }

    func simulateAppActivation(_ app: RunningAppSnapshot) {
        environmentEventCallback?(.applicationActivated(app))
    }

    func simulateAppDeactivation(_ app: RunningAppSnapshot) {
        environmentEventCallback?(.applicationDeactivated(app))
    }

    func simulateAppHidden(_ app: RunningAppSnapshot) {
        environmentEventCallback?(.applicationHidden(app))
    }

    func simulateAppUnhidden(_ app: RunningAppSnapshot) {
        environmentEventCallback?(.applicationUnhidden(app))
    }

    func simulateSpaceChange() {
        environmentEventCallback?(.activeSpaceDidChange)
    }

    func simulateOwnAppStateChanged() {
        environmentEventCallback?(.ownApplicationStateChanged)
    }

    func simulateOwnWindowFocusChanged() {
        environmentEventCallback?(.ownWindowFocusChanged)
    }

    func updateAXObservers(
        foreignPID: pid_t?,
        dialogElement: AXUIElement?,
        dialogIsSheet: Bool,
        onEvent: @escaping @MainActor () -> Void
    ) {
        updateAXObserversCallCount += 1
        axEventCallback = onEvent
    }

    func simulateAXEvent() {
        axEventCallback?()
    }

    func stopAXObservers() {
        stopAXObserversCallCount += 1
        axEventCallback = nil
    }
}

private final class RecordingKeyPoster: KeyEventPosting, @unchecked Sendable {
    private let lock = NSLock()
    private var chords: [SyntheticKeyChord] = []
    private let onPost: (@Sendable (SyntheticKeyChord) -> Void)?

    init(onPost: (@Sendable (SyntheticKeyChord) -> Void)? = nil) {
        self.onPost = onPost
    }

    var postedChords: [SyntheticKeyChord] {
        lock.withLock { chords }
    }

    func postKeyChord(_ chord: SyntheticKeyChord) throws {
        lock.withLock { chords.append(chord) }
        onPost?(chord)
    }
}

private final class MockGoToUIInspector: GoToUIInspecting, @unchecked Sendable {
    private let lock = NSLock()
    private var states: [GoToUIState]
    private let fallbackState: GoToUIState
    private let allowsDirectSetValue: Bool
    private var _focusCalls = 0
    private var _raiseCalls = 0

    var focusCalls: Int { lock.withLock { _focusCalls } }
    var raiseCalls: Int { lock.withLock { _raiseCalls } }

    init(
        states: [GoToUIState],
        fallbackState: GoToUIState = .closed,
        allowsDirectSetValue: Bool = false
    ) {
        self.states = states
        self.fallbackState = fallbackState
        self.allowsDirectSetValue = allowsDirectSetValue
    }

    func inspect(hostPID: pid_t, dialog: OpenSaveDialogInfo) -> GoToUIState {
        lock.withLock {
            if states.isEmpty {
                return fallbackState
            }
            return states.removeFirst()
        }
    }

    func focusPathTextField(hostPID: pid_t, dialog: OpenSaveDialogInfo) -> Bool {
        lock.withLock {
            _focusCalls += 1
            return true
        }
    }

    func setPathTextFieldValue(_ value: String, hostPID: pid_t, dialog: OpenSaveDialogInfo) -> Bool {
        allowsDirectSetValue
    }

    func raiseDialog(hostPID: pid_t, dialog: OpenSaveDialogInfo) -> Bool {
        lock.withLock {
            _raiseCalls += 1
            return true
        }
    }
}

private final class MockHostAppActivator: HostAppActivating, @unchecked Sendable {
    private let succeeds: Bool
    @MainActor private var recordedPIDs: [pid_t] = []
    @MainActor private var currentlyFrontmost: Bool = true

    @MainActor var activatedPIDs: [pid_t] { recordedPIDs }

    init(succeeds: Bool) {
        self.succeeds = succeeds
    }

    @MainActor
    func simulateFocusLost() {
        currentlyFrontmost = false
    }

    @MainActor
    func activateHostApplication(pid: pid_t) -> Bool {
        recordedPIDs.append(pid)
        if succeeds {
            currentlyFrontmost = true
        }
        return succeeds
    }

    @MainActor
    func isHostApplicationFrontmost(pid: pid_t) -> Bool {
        currentlyFrontmost
    }
}

private final class RecordingSleeper: NavigationSleeper, @unchecked Sendable {
    private let lock = NSLock()
    private var durations: [Duration] = []
    private let onSleep: (@Sendable (Duration) async -> Void)?

    init(onSleep: (@Sendable (Duration) async -> Void)? = nil) {
        self.onSleep = onSleep
    }

    var recordedDurations: [Duration] {
        lock.withLock { durations }
    }

    func sleep(for duration: Duration) async throws {
        lock.withLock { durations.append(duration) }
        await onSleep?(duration)
    }
}

private final class MockPasteboardController: PasteboardControlling, @unchecked Sendable {
    struct Summary: Sendable {
        let currentString: String?
        let lastWrittenString: String?
        let restoreCalls: Int
        let lastRestoreSucceeded: Bool?
    }

    private let lock = NSLock()
    private var changeCount: Int = 10
    private var currentItems: [PasteboardSnapshot.Item]
    private var lastWritten: String?
    private var restoreCount: Int = 0
    private var lastRestoreResult: Bool?

    init(initialString: String?) {
        if let initialString {
            self.currentItems = [
                PasteboardSnapshot.Item(dataByType: [NSPasteboard.PasteboardType.string.rawValue: Data(initialString.utf8)])
            ]
        } else {
            self.currentItems = []
        }
    }

    func simulateExternalCopy(_ string: String) {
        lock.withLock {
            changeCount += 1
            currentItems = [
                PasteboardSnapshot.Item(dataByType: [NSPasteboard.PasteboardType.string.rawValue: Data(string.utf8)])
            ]
        }
    }

    @MainActor
    func snapshot() -> PasteboardSnapshot {
        lock.withLock {
            PasteboardSnapshot(items: currentItems, originalChangeCount: changeCount)
        }
    }

    @MainActor
    func writeTransientString(_ string: String) -> Int {
        lock.withLock {
            changeCount += 1
            lastWritten = string
            currentItems = [
                PasteboardSnapshot.Item(dataByType: [
                    NSPasteboard.PasteboardType.string.rawValue: Data(string.utf8),
                    PasteboardTransientMarkers.transientTypeRawValue: Data(),
                    PasteboardTransientMarkers.autoGeneratedTypeRawValue: Data(),
                    PasteboardTransientMarkers.concealedTypeRawValue: Data()
                ])
            ]
            return changeCount
        }
    }

    @MainActor
    func restore(_ snapshot: PasteboardSnapshot, expectedChangeCount: Int) -> Bool {
        lock.withLock {
            restoreCount += 1
            guard changeCount == expectedChangeCount else {
                lastRestoreResult = false
                return false
            }
            changeCount += 1
            currentItems = snapshot.items
            lastRestoreResult = true
            return true
        }
    }

    func stateSummary() -> Summary {
        lock.withLock {
            let currentStr = currentItems.first?.dataByType[NSPasteboard.PasteboardType.string.rawValue]
                .flatMap { String(data: $0, encoding: .utf8) }
            return Summary(
                currentString: currentStr,
                lastWrittenString: lastWritten,
                restoreCalls: restoreCount,
                lastRestoreSucceeded: lastRestoreResult
            )
        }
    }
}
