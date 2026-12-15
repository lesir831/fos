import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import XCTest
@testable import FOS

@MainActor
final class UIBuilderTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var notificationCenter: NotificationCenter!
    private var settings: FOSSettings!

    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
        suiteName = "net.lesir.fos.uitests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        notificationCenter = NotificationCenter()
        settings = FOSSettings(
            userDefaults: defaults,
            notificationCenter: notificationCenter,
            syncLaunchAtLoginWithSystem: false
        )
    }

    override func tearDown() async throws {
        defaults?.removePersistentDomain(forName: suiteName)
        settings = nil
        notificationCenter = nil
        defaults = nil
        suiteName = nil
        try await super.tearDown()
    }

    // MARK: - Helpers

    private func makeSampleEntries() -> [ScoredFolderEntry] {
        let matcher = FuzzyMatcher()
        let entries: [FolderEntry] = [
            FolderEntry(
                url: URL(fileURLWithPath: "/Users/test/code/fos"),
                source: .finder,
                isActive: true,
                rank: 0,
                secondarySources: [.qspace]
            ),
            FolderEntry(
                url: URL(fileURLWithPath: "/Users/test/Documents/设计文档"),
                source: .bloom,
                isActive: false,
                rank: 1
            ),
            FolderEntry(
                url: URL(fileURLWithPath: "/Users/test/Downloads"),
                source: .qspace,
                isActive: false,
                rank: 2
            ),
            FolderEntry(
                url: URL(fileURLWithPath: "/Users/test/Workspace/Notes"),
                source: .favorite,
                isActive: false,
                rank: 3
            )
        ]
        return matcher.filter(entries, query: "")
    }

    private func makeDialog(
        frame: CGRect = CGRect(x: 320, y: 360, width: 700, height: 420),
        kind: DialogKind = .open,
        windowNumber: CGWindowID = 42
    ) -> OpenSaveDialogInfo {
        OpenSaveDialogInfo(
            pid: 5001,
            hostAppPID: 5001,
            appBundleID: "com.apple.TextEdit",
            appName: "TextEdit",
            dialogKind: kind,
            frame: frame,
            windowNumber: windowNumber,
            title: "Open",
            isSheet: false,
            isPowerboxPanel: false
        )
    }

    // MARK: - 1. Docking Geometry Tests

    func testComputePanelFrameNormalBelowDialogDocking() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let dialog = CGRect(x: 320, y: 320, width: 760, height: 460)
        settings.barWidthMode = .matchDialog
        settings.barVerticalOffset = 6

        let frame = computePanelFrame(for: dialog, barHeight: 240, settings: settings, screens: [screen])

        XCTAssertEqual(frame.width, 760)
        XCTAssertEqual(frame.height, 240)
        XCTAssertEqual(frame.origin.x, 320)
        // Below dialog in AppKit bottom-left coordinates: dialog.minY - gap - barHeight = 320 - 6 - 240 = 74
        XCTAssertEqual(frame.origin.y, 74)
        XCTAssertTrue(screen.contains(frame))
    }

    func testComputePanelFrameBottomEdgeFlipsAboveDialog() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 875)
        // Dialog near bottom of screen: only 80pt below, insufficient for 240pt bar.
        let dialog = CGRect(x: 320, y: 80, width: 760, height: 460)
        settings.barWidthMode = .matchDialog
        settings.barVerticalOffset = 8

        let frame = computePanelFrame(for: dialog, barHeight: 240, settings: settings, screens: [screen])

        // Should flip cleanly above dialog: dialog.maxY + gap = 540 + 8 = 548
        XCTAssertEqual(frame.origin.x, 320)
        XCTAssertEqual(frame.origin.y, 548)
        XCTAssertEqual(frame.width, 760)
        XCTAssertEqual(frame.height, 240)
        XCTAssertTrue(screen.contains(frame))
    }

    func testComputePanelFrameFullHeightDialogHugsBottomVisibleFrame() {
        let screen = CGRect(x: 0, y: 25, width: 1440, height: 850) // e.g., dock at bottom (y=25)
        // Dialog fills almost entire height: neither below nor above fits 260pt bar.
        let dialog = CGRect(x: 200, y: 60, width: 800, height: 780)
        settings.barWidthMode = .matchDialog
        settings.barVerticalOffset = 6

        let frame = computePanelFrame(for: dialog, barHeight: 260, settings: settings, screens: [screen])

        XCTAssertEqual(frame.origin.y, screen.minY)
        XCTAssertTrue(screen.contains(frame))
    }

    func testComputePanelFrameHorizontalClampingLeftAndRight() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 875)
        settings.barWidthMode = .matchDialog
        settings.barVerticalOffset = 6

        // Dialog overhanging left edge
        let leftDialog = CGRect(x: -120, y: 350, width: 600, height: 400)
        let leftFrame = computePanelFrame(for: leftDialog, barHeight: 200, settings: settings, screens: [screen])
        XCTAssertEqual(leftFrame.minX, screen.minX)
        XCTAssertTrue(screen.contains(leftFrame))

        // Dialog overhanging right edge
        let rightDialog = CGRect(x: 1100, y: 350, width: 600, height: 400)
        let rightFrame = computePanelFrame(for: rightDialog, barHeight: 200, settings: settings, screens: [screen])
        XCTAssertEqual(rightFrame.maxX, screen.maxX)
        XCTAssertTrue(screen.contains(rightFrame))
    }

    func testComputePanelFrameWidthClampingAndModes() {
        let screen = CGRect(x: 0, y: 0, width: 1600, height: 960)
        settings.barVerticalOffset = 6

        // Match dialog clamps narrow dialog (< 420) up to 420 and centers under dialog
        settings.barWidthMode = .matchDialog
        let narrowDialog = CGRect(x: 500, y: 350, width: 300, height: 400) // midX = 650
        let narrowFrame = computePanelFrame(for: narrowDialog, barHeight: 200, settings: settings, screens: [screen])
        XCTAssertEqual(narrowFrame.width, 420)
        XCTAssertEqual(narrowFrame.origin.x, 440) // 650 - 210

        // Match dialog clamps ultra-wide dialog (> 880) down to 880 and centers
        let wideDialog = CGRect(x: 200, y: 350, width: 1200, height: 400) // midX = 800
        let wideFrame = computePanelFrame(for: wideDialog, barHeight: 200, settings: settings, screens: [screen])
        XCTAssertEqual(wideFrame.width, 880)
        XCTAssertEqual(wideFrame.origin.x, 360) // 800 - 440

        // Compact fixed width = 460
        settings.barWidthMode = .compact
        let compactFrame = computePanelFrame(for: wideDialog, barHeight: 200, settings: settings, screens: [screen])
        XCTAssertEqual(compactFrame.width, 460)
        XCTAssertEqual(compactFrame.origin.x, 570) // 800 - 230

        // Wide fixed width = 640
        settings.barWidthMode = .wide
        let fixedWideFrame = computePanelFrame(for: narrowDialog, barHeight: 200, settings: settings, screens: [screen])
        XCTAssertEqual(fixedWideFrame.width, 640)
        XCTAssertEqual(fixedWideFrame.origin.x, 330) // 650 - 320
    }

    func testComputePanelFrameMultiDisplayOffsetCoordinates() {
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let rightExternal = CGRect(x: 1440, y: 120, width: 1920, height: 1055)
        let leftExternal = CGRect(x: -1920, y: 0, width: 1920, height: 1055)
        let screens = [primary, rightExternal, leftExternal]

        settings.barWidthMode = .matchDialog
        settings.barVerticalOffset = 6

        // Dialog on right external monitor overhanging its right edge (maxX = 3360)
        let dialogOnRight = CGRect(x: 2900, y: 500, width: 700, height: 420)
        let rightPanel = computePanelFrame(for: dialogOnRight, barHeight: 220, settings: settings, screens: screens)
        XCTAssertEqual(rightPanel.maxX, rightExternal.maxX)
        XCTAssertEqual(rightPanel.origin.y, 500 - 6 - 220)
        XCTAssertTrue(rightExternal.contains(rightPanel))

        // Dialog on left external monitor (negative X) near bottom -> flips above dialog
        let dialogOnLeft = CGRect(x: -1400, y: 90, width: 620, height: 440)
        let leftPanel = computePanelFrame(for: dialogOnLeft, barHeight: 220, settings: settings, screens: screens)
        XCTAssertEqual(leftPanel.origin.x, -1400)
        XCTAssertEqual(leftPanel.origin.y, 90 + 440 + 6)
        XCTAssertTrue(leftExternal.contains(leftPanel))
    }

    // MARK: - 2. QuickJumpBarController State & Navigation Tests

    func testQuickJumpBarPanelConfigurationAndShowHide() {
        let mockScreen = CGRect(x: 0, y: 0, width: 1440, height: 875)
        let controller = QuickJumpBarController(
            settings: settings,
            screensProvider: { [mockScreen] },
            accessibilityTrustProvider: { true }
        )
        defer { controller.hide() }

        XCTAssertEqual(controller.panel.identifier, FOSWindowIdentifiers.floatingBarPanel)
        XCTAssertTrue(controller.panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertTrue(controller.panel.styleMask.contains(.borderless))
        XCTAssertFalse(controller.panel.isMovable)
        XCTAssertFalse(controller.panel.hidesOnDeactivate)
        XCTAssertEqual(controller.panel.level, FloatingBarPanel.preferredWindowLevel)
        XCTAssertFalse(controller.isVisible)

        let entries = makeSampleEntries()
        let dialog = makeDialog(frame: CGRect(x: 300, y: 380, width: 700, height: 400))
        controller.show(attachedTo: dialog, entries: entries, query: "")

        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(controller.displayedEntries.count, 4)
        XCTAssertEqual(controller.selectedIndex, 0)
        XCTAssertEqual(controller.panel.frame.width, 700)
        XCTAssertTrue(mockScreen.contains(controller.panel.frame))

        controller.hide()
        XCTAssertFalse(controller.isVisible)
    }

    func testQuickJumpBarSelectionWrapAndShortcuts() {
        final class SpyDelegate: QuickJumpBarDelegate {
            var queries: [String] = []
            var selectedEntries: [FolderEntry] = []
            var dismissCount = 0
            var refreshCount = 0
            var toggledFavorites: [URL] = []
            var preferencesCount = 0

            func quickJumpBar(_ bar: any QuickJumpBarControlling, didChangeQuery query: String) {
                queries.append(query)
            }
            func quickJumpBar(_ bar: any QuickJumpBarControlling, didSelectEntry entry: FolderEntry) {
                selectedEntries.append(entry)
            }
            func quickJumpBarDidRequestDismiss(_ bar: any QuickJumpBarControlling) {
                dismissCount += 1
            }
            func quickJumpBarDidRequestRefresh(_ bar: any QuickJumpBarControlling) {
                refreshCount += 1
            }
            func quickJumpBar(_ bar: any QuickJumpBarControlling, didToggleFavorite url: URL) {
                toggledFavorites.append(url)
            }
            func quickJumpBarDidRequestPreferences(_ bar: any QuickJumpBarControlling) {
                preferencesCount += 1
            }
        }

        let spy = SpyDelegate()
        let controller = QuickJumpBarController(
            settings: settings,
            screensProvider: { [CGRect(x: 0, y: 0, width: 1440, height: 875)] },
            accessibilityTrustProvider: { true }
        )
        defer { controller.hide() }
        controller.delegate = spy

        let entries = makeSampleEntries()
        controller.show(attachedTo: makeDialog(), entries: entries, query: "")
        XCTAssertEqual(controller.selectedIndex, 0)

        // Wrap upward from 0 -> last (3)
        controller.moveSelectionUp()
        XCTAssertEqual(controller.selectedIndex, 3)

        // Wrap downward from 3 -> 0
        controller.moveSelectionDown()
        XCTAssertEqual(controller.selectedIndex, 0)

        // Move down to 1 and confirm
        controller.moveSelectionDown()
        XCTAssertEqual(controller.selectedIndex, 1)
        controller.confirmSelection()
        XCTAssertEqual(spy.selectedEntries.last?.path, entries[1].entry.path)

        // Shortcut ⌘3 (index 2) jumps immediately to row 2
        controller.selectShortcut(index: 2)
        XCTAssertEqual(controller.selectedIndex, 2)
        XCTAssertEqual(spy.selectedEntries.last?.path, entries[2].entry.path)

        // Out-of-bounds shortcut index does nothing
        let countBefore = spy.selectedEntries.count
        controller.selectShortcut(index: 8)
        XCTAssertEqual(spy.selectedEntries.count, countBefore)

        // Empty list bounds safety
        controller.updateEntries([])
        XCTAssertEqual(controller.selectedIndex, -1)
        controller.moveSelectionDown()
        controller.moveSelectionUp()
        XCTAssertEqual(controller.selectedIndex, -1)
    }

    func testQuickJumpBarEscapeClearsQueryFirstThenDismisses() {
        final class SpyDelegate: QuickJumpBarDelegate {
            var queries: [String] = []
            var dismissCount = 0

            func quickJumpBar(_ bar: any QuickJumpBarControlling, didChangeQuery query: String) {
                queries.append(query)
            }
            func quickJumpBar(_ bar: any QuickJumpBarControlling, didSelectEntry entry: FolderEntry) {}
            func quickJumpBarDidRequestDismiss(_ bar: any QuickJumpBarControlling) {
                dismissCount += 1
            }
            func quickJumpBarDidRequestRefresh(_ bar: any QuickJumpBarControlling) {}
            func quickJumpBar(_ bar: any QuickJumpBarControlling, didToggleFavorite url: URL) {}
            func quickJumpBarDidRequestPreferences(_ bar: any QuickJumpBarControlling) {}
        }

        let spy = SpyDelegate()
        let controller = QuickJumpBarController(
            settings: settings,
            screensProvider: { [CGRect(x: 0, y: 0, width: 1440, height: 875)] },
            accessibilityTrustProvider: { true }
        )
        defer { controller.hide() }
        controller.delegate = spy

        controller.show(attachedTo: makeDialog(), entries: makeSampleEntries(), query: "fos")
        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(controller.currentQuery, "fos")

        // First Escape clears non-empty query without dismissing bar
        controller.handleEscape()
        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(controller.currentQuery, "")
        XCTAssertEqual(spy.queries, [""])
        XCTAssertEqual(spy.dismissCount, 0)

        // Second Escape (query empty) dismisses and hides bar
        controller.handleEscape()
        XCTAssertFalse(controller.isVisible)
        XCTAssertEqual(spy.dismissCount, 1)
    }

    func testQuickJumpBarSourceFilterPillFiltering() {
        let controller = QuickJumpBarController(
            settings: settings,
            screensProvider: { [CGRect(x: 0, y: 0, width: 1440, height: 875)] },
            accessibilityTrustProvider: { true }
        )
        defer { controller.hide() }

        let entries = makeSampleEntries()
        controller.updateFavoritePaths(["/Users/test/code/fos", "/Users/test/Workspace/Notes"])
        controller.show(attachedTo: makeDialog(), entries: entries, query: "")
        XCTAssertEqual(controller.displayedEntries.count, 4)

        // Finder filter matches primary Finder entry
        controller.setSourceFilter(.finder)
        XCTAssertEqual(controller.activeSourceFilter, .finder)
        XCTAssertEqual(controller.displayedEntries.map(\.entry.path), ["/Users/test/code/fos"])

        // QSpace filter matches BOTH primary QSpace AND deduplicated secondarySource [.qspace]
        controller.setSourceFilter(.qspace)
        XCTAssertEqual(controller.displayedEntries.count, 2)
        XCTAssertTrue(controller.displayedEntries.contains(where: { $0.entry.path == "/Users/test/code/fos" }))
        XCTAssertTrue(controller.displayedEntries.contains(where: { $0.entry.path == "/Users/test/Downloads" }))

        // Bloom filter matches Bloom entry
        controller.setSourceFilter(.bloom)
        XCTAssertEqual(controller.displayedEntries.map(\.entry.path), ["/Users/test/Documents/设计文档"])

        // Favorite filter matches both `.favorite` source AND pinned Finder folder in favoritePaths
        controller.setSourceFilter(.favorite)
        XCTAssertEqual(controller.displayedEntries.count, 2)
        XCTAssertTrue(controller.displayedEntries.contains(where: { $0.entry.path == "/Users/test/code/fos" }))
        XCTAssertTrue(controller.displayedEntries.contains(where: { $0.entry.path == "/Users/test/Workspace/Notes" }))

        // Reset to All restores all 4
        controller.setSourceFilter(.all)
        XCTAssertEqual(controller.displayedEntries.count, 4)
    }

    func testQuickJumpBarLoadingAndStatusMessageHeightAdjustment() {
        let controller = QuickJumpBarController(
            settings: settings,
            screensProvider: { [CGRect(x: 0, y: 0, width: 1440, height: 875)] },
            accessibilityTrustProvider: { true }
        )
        defer { controller.hide() }

        controller.show(attachedTo: makeDialog(), entries: makeSampleEntries(), query: "")
        let baselineHeight = controller.viewController.preferredBarHeight(maxVisibleRows: settings.maxVisibleRows)

        controller.setLoading(true)
        XCTAssertTrue(controller.viewController.isLoading)
        controller.setLoading(false)
        XCTAssertFalse(controller.viewController.isLoading)

        // Status/error toasts render inline inside the persistent footer with ZERO panel height jitter.
        XCTAssertEqual(FOSTheme.statusToastHeight, 0)
        controller.setStatusMessage("Navigation failed", isError: true)
        XCTAssertEqual(controller.viewController.statusMessage, "Navigation failed")
        XCTAssertTrue(controller.viewController.statusIsError)
        let toastHeight = controller.viewController.preferredBarHeight(maxVisibleRows: settings.maxVisibleRows)
        XCTAssertEqual(toastHeight, baselineHeight)

        controller.setStatusMessage(nil, isError: false)
        XCTAssertNil(controller.viewController.statusMessage)
        XCTAssertFalse(controller.viewController.statusIsError)
        let restoredHeight = controller.viewController.preferredBarHeight(maxVisibleRows: settings.maxVisibleRows)
        XCTAssertEqual(restoredHeight, baselineHeight)
    }

    func testSelectionAwareFuzzyHighlightAvoidsBoxyBackgroundOnSelectedRow() {
        let matcher = FuzzyMatcher()
        let entry = FolderEntry(url: URL(fileURLWithPath: "/Users/test/code/fos"), source: .finder)
        let scored = matcher.score(entry: entry, query: "fos")
        XCTAssertNotNil(scored)

        let ranges = scored?.displayNameMatchedRanges ?? []
        XCTAssertFalse(ranges.isEmpty)

        let unselected = FOSTheme.highlightedAttributedString(
            text: entry.displayName,
            matchedRanges: ranges,
            baseFont: FOSTheme.rowTitleFont,
            highlightFont: FOSTheme.rowTitleHighlightFont,
            baseColor: .labelColor,
            isSelected: false
        )
        let selected = FOSTheme.highlightedAttributedString(
            text: entry.displayName,
            matchedRanges: ranges,
            baseFont: FOSTheme.rowTitleFont,
            highlightFont: FOSTheme.rowTitleHighlightFont,
            baseColor: .labelColor,
            isSelected: true
        )

        let nsRange = (entry.displayName as NSString).range(of: "fos")
        XCTAssertNotEqual(nsRange.location, NSNotFound)

        // Unselected row keeps subtle low-alpha highlight fill without underline.
        XCTAssertEqual(unselected.attribute(.font, at: nsRange.location, effectiveRange: nil) as? NSFont, FOSTheme.rowTitleHighlightFont)
        XCTAssertNotNil(unselected.attribute(.backgroundColor, at: nsRange.location, effectiveRange: nil))
        XCTAssertNil(unselected.attribute(.underlineStyle, at: nsRange.location, effectiveRange: nil))

        // Selected row uses crisp bold + subtle underline and ZERO boxy background color.
        XCTAssertEqual(selected.attribute(.font, at: nsRange.location, effectiveRange: nil) as? NSFont, FOSTheme.rowTitleHighlightFont)
        XCTAssertNil(selected.attribute(.backgroundColor, at: nsRange.location, effectiveRange: nil))
        XCTAssertEqual(
            selected.attribute(.underlineStyle, at: nsRange.location, effectiveRange: nil) as? Int,
            NSUnderlineStyle.single.rawValue
        )
        XCTAssertNotNil(selected.attribute(.underlineColor, at: nsRange.location, effectiveRange: nil))
    }

    func testHighlightedAttributedStringSupportsASCIIAndCJK() {
        let matcher = FuzzyMatcher()
        let entry = FolderEntry(url: URL(fileURLWithPath: "/Users/test/项目文档FOS"), source: .finder)
        let scored = matcher.score(entry: entry, query: "文档")
        XCTAssertNotNil(scored)

        let attributed = FOSTheme.highlightedAttributedString(
            text: entry.displayName,
            matchedRanges: scored?.displayNameMatchedRanges ?? [],
            baseFont: FOSTheme.rowTitleFont,
            highlightFont: FOSTheme.rowTitleHighlightFont,
            baseColor: .labelColor
        )
        XCTAssertEqual(attributed.string, "项目文档FOS")

        // Verify matched range got highlight font applied
        let nsRange = (attributed.string as NSString).range(of: "文档")
        let font = attributed.attribute(.font, at: nsRange.location, effectiveRange: nil) as? NSFont
        XCTAssertEqual(font, FOSTheme.rowTitleHighlightFont)
    }

    func testResultsTablePlainStyleAndZeroRowClippingWithAndWithoutStatusToast() {
        let controller = QuickJumpBarController(
            settings: settings,
            screensProvider: { [CGRect(x: 0, y: 0, width: 1440, height: 900)] },
            accessibilityTrustProvider: { true }
        )
        defer { controller.hide() }

        let listView = controller.viewController.resultsListView

        // Case A: 1 row with bottom status toast visible — Row 0 must stay 100% inside listView bounds.
        let oneEntry = Array(makeSampleEntries().prefix(1))
        controller.show(attachedTo: makeDialog(frame: CGRect(x: 300, y: 400, width: 700, height: 420)), entries: oneEntry, query: "")
        controller.setStatusMessage("Jumping to fos…", isError: false)
        controller.panel.layoutIfNeeded()

        guard let row0Rect = listView.rectForVisibleEntry(at: 0) else {
            return XCTFail("Expected visible row 0")
        }
        XCTAssertEqual(row0Rect.minY, FOSTheme.listVerticalPadding, accuracy: 0.5)
        XCTAssertEqual(row0Rect.height, FOSTheme.rowHeight, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(row0Rect.minY, listView.bounds.minY - 0.5)
        XCTAssertLessThanOrEqual(row0Rect.maxY, listView.bounds.maxY + 0.5)

        // Case B: 6 rows (within default maxVisibleRows = 8) — first and last rows must fit without clipping.
        controller.setStatusMessage(nil, isError: false)
        let sixEntries = (0..<6).map { idx in
            ScoredFolderEntry(
                entry: FolderEntry(
                    url: URL(fileURLWithPath: "/Users/test/folder-\(idx)"),
                    source: .finder,
                    rank: idx
                ),
                score: 0
            )
        }
        controller.updateEntries(sixEntries)
        controller.panel.layoutIfNeeded()

        guard let firstRect = listView.rectForVisibleEntry(at: 0),
              let lastRect = listView.rectForVisibleEntry(at: 5) else {
            return XCTFail("Expected visible rows 0..5")
        }
        XCTAssertGreaterThanOrEqual(firstRect.minY, listView.bounds.minY - 0.5)
        XCTAssertLessThanOrEqual(lastRect.maxY, listView.bounds.maxY + 0.5)
    }

    func testUpdateFavoritePathsPreservesTableRowSelection() {
        let controller = QuickJumpBarController(
            settings: settings,
            screensProvider: { [CGRect(x: 0, y: 0, width: 1440, height: 900)] },
            accessibilityTrustProvider: { true }
        )
        defer { controller.hide() }

        let entries = makeSampleEntries()
        controller.show(attachedTo: makeDialog(), entries: entries, query: "")
        controller.moveSelectionDown()
        XCTAssertEqual(controller.selectedIndex, 1)
        XCTAssertEqual(controller.viewController.resultsListView.selectedRow, 1)

        // Updating favorites refreshes pooled rows but must keep row 1 visibly selected.
        controller.updateFavoritePaths(["/Users/test/Documents/设计文档"])
        XCTAssertEqual(controller.selectedIndex, 1)
        XCTAssertEqual(controller.viewController.resultsListView.selectedRow, 1)
        let rowView = controller.viewController.resultsListView.visibleRowView(forEntryIndex: 1)
        XCTAssertEqual(rowView?.isSelected, true)
    }

    func testFloatingBarPanelEditShortcutsAndIMEGuardSymmetry() {
        let controller = QuickJumpBarController(
            settings: settings,
            screensProvider: { [CGRect(x: 0, y: 0, width: 1440, height: 900)] },
            accessibilityTrustProvider: { true }
        )
        defer { controller.hide() }

        controller.show(attachedTo: makeDialog(), entries: makeSampleEntries(), query: "hello")
        controller.focusSearchField()

        let searchInput = controller.viewController.searchField
        XCTAssertTrue(controller.panel.firstResponder === searchInput, "Expected QuickJumpSearchField to be first responder after focusSearchField()")

        // Collapse selection to end, then dispatch Cmd+A through performKeyEquivalent (non-activating panel path).
        searchInput.selectionRange = NSRange(location: 5, length: 0)
        if let cmdA = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: controller.panel.windowNumber,
            context: nil,
            characters: "a",
            charactersIgnoringModifiers: "a",
            isARepeat: false,
            keyCode: UInt16(kVK_ANSI_A)
        ) {
            XCTAssertTrue(controller.panel.performKeyEquivalent(with: cmdA))
            XCTAssertEqual(searchInput.selectionRange, NSRange(location: 0, length: 5))
        } else {
            XCTFail("Failed to construct synthetic Cmd+A NSEvent")
        }

        // Verify Cmd+Z and Shift+Cmd+Z are also handled by performKeyEquivalent when editing text.
        if let cmdZ = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: controller.panel.windowNumber,
            context: nil,
            characters: "z",
            charactersIgnoringModifiers: "z",
            isARepeat: false,
            keyCode: UInt16(kVK_ANSI_Z)
        ) {
            XCTAssertTrue(controller.panel.performKeyEquivalent(with: cmdZ))
        }
        if let shiftCmdZ = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: controller.panel.windowNumber,
            context: nil,
            characters: "Z",
            charactersIgnoringModifiers: "z",
            isARepeat: false,
            keyCode: UInt16(kVK_ANSI_Z)
        ) {
            XCTAssertTrue(controller.panel.performKeyEquivalent(with: shiftCmdZ))
        }

        // IME guard symmetry: when marked text is active, Return via performKeyEquivalent must NOT invoke onKeyDown.
        var interceptedNonCommandWhileComposing = false
        let originalHandler = controller.panel.onKeyDown
        controller.panel.onKeyDown = { event in
            if Int(event.keyCode) == kVK_Return {
                interceptedNonCommandWhileComposing = true
                return true
            }
            return originalHandler?(event) ?? false
        }
        defer { controller.panel.onKeyDown = originalHandler }

        searchInput.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(searchInput.hasMarkedText())

        if let returnEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: controller.panel.windowNumber,
            context: nil,
            characters: "\r",
            charactersIgnoringModifiers: "\r",
            isARepeat: false,
            keyCode: UInt16(kVK_Return)
        ) {
            _ = controller.panel.performKeyEquivalent(with: returnEvent)
            XCTAssertFalse(interceptedNonCommandWhileComposing)
        }
    }

    func testDarkModeAppearanceRefreshAndTransparentSearchField() {
        let controller = QuickJumpBarController(
            settings: settings,
            screensProvider: { [CGRect(x: 0, y: 0, width: 1440, height: 900)] },
            accessibilityTrustProvider: { false }
        )
        defer { controller.hide() }

        let searchField = controller.viewController.searchField
        XCTAssertFalse(searchField.isBordered)
        XCTAssertFalse(searchField.isBezeled)
        XCTAssertFalse(searchField.drawsBackground)
        XCTAssertEqual(searchField.backgroundColor, .clear)

        controller.show(attachedTo: makeDialog(), entries: makeSampleEntries(), query: "fos")
        controller.focusSearchField()
        XCTAssertNil(controller.panel.fieldEditor(false, for: searchField))
        XCTAssertFalse(searchField.drawsBackground)
        XCTAssertEqual(searchField.backgroundColor, .clear)

        // Toggle Light <-> Dark appearance live and verify glass surface border color adapts cleanly.
        func resolveBorderColor(in rootView: NSView) -> CGColor? {
            if let direct = rootView.layer?.borderColor, (rootView.layer?.borderWidth ?? 0) > 0 {
                return direct
            }
            for sublayer in rootView.layer?.sublayers ?? [] {
                if let color = sublayer.borderColor, sublayer.borderWidth > 0 {
                    return color
                }
            }
            for subview in rootView.subviews {
                if let color = subview.layer?.borderColor, (subview.layer?.borderWidth ?? 0) > 0 {
                    return color
                }
            }
            return nil
        }

        controller.panel.appearance = NSAppearance(named: .darkAqua)
        controller.viewController.view.viewDidChangeEffectiveAppearance()
        let darkBorder = resolveBorderColor(in: controller.viewController.view)

        controller.panel.appearance = NSAppearance(named: .aqua)
        controller.viewController.view.viewDidChangeEffectiveAppearance()
        let lightBorder = resolveBorderColor(in: controller.viewController.view)

        XCTAssertNotNil(darkBorder)
        XCTAssertNotNil(lightBorder)
        XCTAssertNotEqual(darkBorder, lightBorder)
    }

    // MARK: - 3. StatusBarController Tests

    func testMenuBarUsesTheSameTemplateAndPausedStateWithAndWithoutMenuHelper() throws {
        settings.isEnabled = false
        let helperURL = URL(fileURLWithPath: "/usr/bin/true")
        for executableURL in [helperURL, nil] {
            let controller = OutOfProcessStatusBarController(
                settings: settings,
                executableURLProvider: { executableURL }
            )
            controller.setup()
            defer { controller.teardown() }

            let button = try XCTUnwrap(controller.statusItem?.button)
            let icon = try XCTUnwrap(button.image)
            XCTAssertTrue(icon.isTemplate)
            XCTAssertEqual(icon.size, NSSize(width: 18, height: 18))
            XCTAssertTrue(button.appearsDisabled)
            XCTAssertTrue(button.isEnabled, "Paused users must still be able to open the menu")

            controller.update(isEnabled: true, isAccessibilityTrusted: true, activeDialog: nil, providerStatuses: [])
            XCTAssertFalse(button.appearsDisabled)
            XCTAssertTrue(button.image === icon)
        }
    }

    func testMenuBarWinksDuringMenuTrackingAndRestoresThePausedTemplate() throws {
        settings.isEnabled = false
        // Exercise the real button action without launching a subprocess in the test runner.
        var executable: URL? = Bundle.main.executableURL
        let external = OutOfProcessStatusBarController(settings: settings, executableURLProvider: { executable })
        let local = StatusBarController(settings: settings)
        external.setup()
        local.setup()
        defer {
            external.teardown()
            local.teardown()
        }
        executable = nil
        let button = try XCTUnwrap(external.statusItem?.button)
        let fallback = try XCTUnwrap(local.statusItem?.button)
        let original = try XCTUnwrap(button.image)
        let fallbackOriginal = try XCTUnwrap(fallback.image)
        let menu = local.menu
        XCTAssertTrue(button.sendAction(button.action, to: button.target))
        local.menuWillOpen(menu)
        let deadline = Date(timeIntervalSinceNow: 0.12)
        while Date() < deadline, RunLoop.main.run(mode: .eventTracking, before: deadline) {}
        XCTAssertEqual(button.image === original, FOSTheme.prefersReducedMotion)
        XCTAssertEqual(fallback.image === fallbackOriginal, FOSTheme.prefersReducedMotion)
        for item in [button, fallback] {
            XCTAssertTrue(item.image?.isTemplate == true)
            XCTAssertEqual(item.image?.size, NSSize(width: 18, height: 18))
            XCTAssertTrue(item.appearsDisabled)
        }
        local.menuDidClose(menu)
        local.teardown()
        XCTAssertTrue(fallback.image === fallbackOriginal)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.45))
        XCTAssertTrue(button.image === original)
    }

    func testStatusBarControllerSetupMenuAndStateUpdates() {
        final class SpyStatusDelegate: StatusBarDelegate {
            var toggleCount = 0
            var permissionCount = 0
            var prefsCount = 0
            var refreshCount = 0
            var quitCount = 0

            func statusBarDidToggleEnabled(_ controller: any StatusBarControlling) { toggleCount += 1 }
            func statusBarDidRequestAccessibilityPermission(_ controller: any StatusBarControlling) { permissionCount += 1 }
            func statusBarDidRequestOpenPreferences(_ controller: any StatusBarControlling) { prefsCount += 1 }
            func statusBarDidRequestRefreshFolders(_ controller: any StatusBarControlling) { refreshCount += 1 }
            func statusBarDidRequestQuit(_ controller: any StatusBarControlling) { quitCount += 1 }
        }

        let spy = SpyStatusDelegate()
        let statusBar = StatusBarController(settings: settings)
        defer { statusBar.teardown() }
        statusBar.delegate = spy

        statusBar.setup()
        XCTAssertNotNil(statusBar.statusItem)

        let statuses = [
            ProviderStatusSummary(kind: .finder, isInstalled: true, isRunning: true, isEnabled: true, openFolderCount: 3),
            ProviderStatusSummary(kind: .bloom, isInstalled: false, isRunning: false, isEnabled: true, openFolderCount: 0),
            ProviderStatusSummary(kind: .qspace, isInstalled: true, isRunning: true, isEnabled: true, openFolderCount: 2)
        ]

        // Untrusted state includes single deduplicated permission CTA (no duplicate disabled warning line)
        statusBar.update(isEnabled: true, isAccessibilityTrusted: false, activeDialog: nil, providerStatuses: statuses)
        let untrustedTitles = statusBar.menu.items.map(\.title)
        XCTAssertTrue(untrustedTitles.contains("启用悬浮筛选栏"))
        XCTAssertTrue(untrustedTitles.contains("授权辅助功能权限…"))
        XCTAssertTrue(untrustedTitles.contains("打开对话框…"))
        XCTAssertTrue(untrustedTitles.contains("存储对话框…"))
        XCTAssertTrue(untrustedTitles.contains("偏好设置…"))
        XCTAssertTrue(untrustedTitles.contains("退出 FOS"))
        XCTAssertFalse(
            statusBar.menu.items.contains { ($0.attributedTitle?.string ?? "").contains("辅助功能权限未授权") },
            "Untrusted permission state should not duplicate a disabled warning row above the CTA"
        )

        // Every actionable menu item carries a crisp SF Symbol image (including Quit).
        let actionableTitles = [
            "启用悬浮筛选栏",
            "授权辅助功能权限…",
            "快速访问文件夹",
            "刷新打开的文件夹",
            "打开对话框…",
            "存储对话框…",
            "偏好设置…",
            "退出 FOS"
        ]
        for expectedTitle in actionableTitles {
            let item = statusBar.menu.items.first(where: { $0.title == expectedTitle })
            XCTAssertNotNil(item, "Expected menu item '\(expectedTitle)'")
            XCTAssertNotNil(item?.image, "Expected SF Symbol image on menu item '\(expectedTitle)'")
        }

        // Copy uses the typographic ellipsis (never "...") and section headers stay short.
        XCTAssertFalse(untrustedTitles.contains { $0.hasSuffix("...") }, "Menu titles should use the single-character ellipsis")
        let sectionHeaders = statusBar.menu.items.filter(\.isSectionHeader).map(\.title)
        XCTAssertEqual(sectionHeaders, ["文件管理器", "测试"])

        // Provider status rows render crisp status dot images without raw Unicode ●/○ prefixes.
        let finderRow = statusBar.menu.items.first { ($0.attributedTitle?.string ?? "").contains("Finder") }
        XCTAssertNotNil(finderRow?.image)
        XCTAssertFalse((finderRow?.attributedTitle?.string ?? "").contains("●"))
        XCTAssertFalse((finderRow?.attributedTitle?.string ?? "").contains("○"))

        // Trusted state removes permission CTA and shows concise trusted confirmation row
        statusBar.update(isEnabled: false, isAccessibilityTrusted: true, activeDialog: makeDialog(), providerStatuses: statuses)
        let trustedTitles = statusBar.menu.items.map(\.title)
        XCTAssertFalse(trustedTitles.contains("授权辅助功能权限…"))
        XCTAssertTrue(
            statusBar.menu.items.contains { ($0.attributedTitle?.string ?? "").contains("辅助功能权限已授权") }
        )

        // Trigger toggle item action programmatically
        if let toggleItem = statusBar.menu.items.first(where: { $0.title == "启用悬浮筛选栏" }),
           let action = toggleItem.action {
            XCTAssertEqual(toggleItem.state, .off)
            _ = statusBar.perform(action)
            XCTAssertEqual(spy.toggleCount, 1)
        } else {
            XCTFail("Expected toggle menu item")
        }
    }

    func testStatusBarControllerMenuWillOpenRefreshesFoldersAndProviderStatusesInPlace() async {
        let fetchedEntries = [
            FolderEntry(url: URL(fileURLWithPath: "/tmp/finder-one", isDirectory: true), source: .finder),
            FolderEntry(url: URL(fileURLWithPath: "/tmp/finder-two", isDirectory: true), source: .finder),
            FolderEntry(url: URL(fileURLWithPath: "/tmp/qspace-one", isDirectory: true), source: .qspace)
        ]

        let statusBar = StatusBarController(
            settings: settings,
            folderProvider: { fetchedEntries }
        )
        defer { statusBar.teardown() }
        statusBar.setup()

        let initialStatuses = [
            ProviderStatusSummary(kind: .finder, isInstalled: true, isRunning: true, isEnabled: true, openFolderCount: 0),
            ProviderStatusSummary(kind: .bloom, isInstalled: false, isRunning: false, isEnabled: true, openFolderCount: 0),
            ProviderStatusSummary(kind: .qspace, isInstalled: true, isRunning: true, isEnabled: true, openFolderCount: 0)
        ]
        statusBar.update(isEnabled: true, isAccessibilityTrusted: true, activeDialog: nil, providerStatuses: initialStatuses)

        statusBar.menuWillOpen(statusBar.menu)
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(statusBar.openFolders.count, 3)
        XCTAssertEqual(statusBar.providerStatuses.first(where: { $0.kind == .finder })?.openFolderCount, 2)
        XCTAssertEqual(statusBar.providerStatuses.first(where: { $0.kind == .qspace })?.openFolderCount, 1)

        let finderItem = statusBar.menu.items.first { ($0.attributedTitle?.string ?? "").contains("Finder") }
        XCTAssertTrue(
            finderItem?.attributedTitle?.string.contains("2 个文件夹") == true,
            "Expected live menu Finder item to reflect refreshed folder count, got: \(finderItem?.attributedTitle?.string ?? "nil")"
        )

        let submenu = statusBar.menu.items.first(where: { $0.title == "快速访问文件夹" })?.submenu
        let submenuPaths = submenu?.items.compactMap { $0.representedObject as? String } ?? []
        XCTAssertTrue(submenuPaths.contains("/tmp/finder-one"))
        XCTAssertTrue(submenuPaths.contains("/tmp/finder-two"))
        XCTAssertTrue(submenuPaths.contains("/tmp/qspace-one"))

        statusBar.menuDidClose(statusBar.menu)
    }

    // MARK: - 4. PreferencesWindowController Tests

    private func aboutIconArtwork() throws -> NSImage {
        // The SwiftPM test runner has its own application icon.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let icon = try XCTUnwrap(NSImage(contentsOf: root.appendingPathComponent("Resources/AppIcon/AppIcon.iconset/icon_256x256.png")))
        return FOSTheme.rasterizedImage(from: icon, size: NSSize(width: 128, height: 128))
    }

    func testAboutWinkTracksRaisedFaceAndKeepsSmileClear() throws {
        let original = try aboutIconArtwork()
        let open = AboutIconHaloView.winkFrame(from: original, openness: 1)
        let pixels = try XCTUnwrap(open.representations.first as? NSBitmapImageRep)

        // Compare both open eyes across their vertical centerlines, ignoring antialiasing.
        func eyeCenter(x: Int) throws -> Double {
            let rows = (98...136).filter { y in
                guard let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return color.greenComponent < 0.4
            }
            XCTAssertGreaterThan(rows.count, 20)
            return Double(try XCTUnwrap(rows.first) + XCTUnwrap(rows.last)) / 2
        }
        XCTAssertEqual(try eyeCenter(x: 111), try eyeCenter(x: 142), accuracy: 1.5)

        // The upturned right corner is the tightest part of the gap.
        for y in 148...155 {
            let color = try XCTUnwrap(pixels.colorAt(x: 166, y: y)?.usingColorSpace(.sRGB))
            XCTAssertLessThan(color.redComponent, 0.3)
            XCTAssertGreaterThan(color.blueComponent, 0.85)
        }
    }

    func testAboutIconClickWinksAndRestoresOriginalArtwork() throws {
        let halo = AboutIconHaloView()
        let button = try XCTUnwrap(halo.subviews.compactMap { $0 as? NSButton }.first)
        let original = try aboutIconArtwork()
        button.image = original
        XCTAssertTrue(button.sendAction(button.action, to: button.target))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.18))
        let frame = try XCTUnwrap(button.image)
        XCTAssertEqual(frame === original, FOSTheme.prefersReducedMotion)
        let before = try XCTUnwrap(original.representations.first as? NSBitmapImageRep)
        let during = try XCTUnwrap(frame.representations.first as? NSBitmapImageRep)
        XCTAssertEqual(before.colorAt(x: 111, y: 117), during.colorAt(x: 111, y: 117))
        if !FOSTheme.prefersReducedMotion {
            XCTAssertNotEqual(before.colorAt(x: 142, y: 121), during.colorAt(x: 142, y: 121))
        }
        XCTAssertTrue(button.sendAction(button.action, to: button.target))
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.45))
        XCTAssertTrue(button.image === original)
    }

    func testPreferencesWindowControllerCreationTabsAndSettingsBindings() {
        let controller = PreferencesWindowController(
            settings: settings,
            notificationCenter: notificationCenter
        )
        defer { controller.closePreferences() }

        guard let window = controller.window else {
            XCTFail("Preferences window should be created on init")
            return
        }

        XCTAssertEqual(window.identifier, FOSWindowIdentifiers.preferencesWindow)
        XCTAssertTrue(window.styleMask.contains(.titled))
        XCTAssertTrue(window.styleMask.contains(.closable))

        // Native macOS .preference NSToolbar configured cleanly
        XCTAssertNotNil(window.toolbar)
        XCTAssertEqual(window.toolbarStyle, .preference)
        XCTAssertEqual(window.toolbar?.displayMode, .iconAndLabel)
        XCTAssertEqual(window.toolbar?.allowsUserCustomization, false)
        XCTAssertEqual(window.toolbar?.items.count, PreferencesTab.allCases.count)

        // Toolbar items are plain native image + label items (no custom bordered views) so the system draws selection.
        for item in window.toolbar?.items ?? [] {
            XCTAssertNil(item.view, "Toolbar item \(item.itemIdentifier.rawValue) should not host a custom view")
            XCTAssertFalse(item.isBordered)
            XCTAssertNotNil(item.image)
            XCTAssertFalse(item.label.isEmpty)
        }

        // preferredContentHeight is measured from each pane's natural fitting height (no voids, no clipping).
        for tab in PreferencesTab.allCases {
            XCTAssertEqual(
                controller.fittingContentHeight(for: tab),
                tab.preferredContentHeight,
                accuracy: 1.0,
                "Tab \(tab) preferredContentHeight should match its pane's fitting height"
            )
        }

        // Quiet defaults: the hotkey reset affordance only appears once the shortcut differs from ⌃⌥G,
        // and the launch-at-login badge only appears when macOS needs attention.
        XCTAssertTrue(controller.isResetHotkeyButtonHidden)
        settings.activationHotkey = ActivationHotkey(keyCode: UInt16(kVK_ANSI_K), modifierFlags: [.command, .shift])
        controller.syncAllControlsFromSettings()
        XCTAssertFalse(controller.isResetHotkeyButtonHidden)
        settings.activationHotkey = .default
        controller.syncAllControlsFromSettings()
        XCTAssertTrue(controller.isResetHotkeyButtonHidden)
        XCTAssertTrue(controller.isLaunchAtLoginBadgeHidden)

        // Width locked to 540pt; each tab auto-sizes top-anchored to its tailored height with zero clipping
        var recordedHeights: [PreferencesTab: CGFloat] = [:]
        let anchorTopY = window.frame.maxY

        func collectAmbiguousViews(in root: NSView) -> [String] {
            var ambiguous: [String] = []
            func walk(_ view: NSView) {
                guard !view.isHidden else { return }
                if view.hasAmbiguousLayout {
                    ambiguous.append("\(type(of: view)) frame=\(view.frame)")
                }
                for child in view.subviews {
                    walk(child)
                }
            }
            walk(root)
            return ambiguous
        }

        for tab in PreferencesTab.allCases {
            controller.selectTab(tab)
            window.layoutIfNeeded()

            XCTAssertEqual(controller.selectedTab, tab)
            XCTAssertEqual(window.title, tab.windowTitle)
            XCTAssertEqual(window.toolbar?.selectedItemIdentifier, tab.toolbarItemIdentifier)

            let contentSize = window.contentRect(forFrameRect: window.frame).size
            XCTAssertEqual(contentSize.width, PreferencesTab.windowWidth, accuracy: 1.0)
            XCTAssertEqual(contentSize.height, tab.preferredContentHeight, accuracy: 1.0)
            XCTAssertEqual(window.frame.maxY, anchorTopY, accuracy: 1.0, "Tab switch should remain top-anchored")
            recordedHeights[tab] = contentSize.height

            // Verify every subview in the active pane fits comfortably inside its bounds
            // with crisp bottom breathing room (~12-28pt), zero clipping, and zero recursive layout ambiguity.
            if let pane = controller.activePaneView {
                let ambiguous = collectAmbiguousViews(in: pane)
                XCTAssertTrue(
                    ambiguous.isEmpty,
                    "Tab \(tab) should have zero recursive ambiguous layout views, found: \(ambiguous)"
                )

                var lowestMinY = pane.bounds.height
                for subview in pane.subviews {
                    lowestMinY = min(lowestMinY, subview.frame.minY)
                    XCTAssertGreaterThanOrEqual(
                        subview.frame.minY,
                        12.0,
                        "Bottom content on tab \(tab) should keep breathing room above bottom edge (got minY=\(subview.frame.minY))"
                    )
                    XCTAssertLessThanOrEqual(
                        subview.frame.maxY,
                        pane.bounds.height + 1.0,
                        "Top content on tab \(tab) should not overflow pane height"
                    )
                }
                XCTAssertLessThanOrEqual(
                    lowestMinY,
                    28.0,
                    "Tab \(tab) should not leave bottom dead whitespace (lowestMinY=\(lowestMinY))"
                )
            } else {
                XCTFail("Expected activePaneView for tab \(tab)")
            }
        }

        // Verify File Managers & About panes are distinctly shorter than General (zero dead whitespace)
        let generalHeight = recordedHeights[.general] ?? 0
        let fileManagersHeight = recordedHeights[.fileManagers] ?? 0
        let aboutHeight = recordedHeights[.about] ?? 0
        XCTAssertLessThan(fileManagersHeight, generalHeight)
        XCTAssertLessThan(aboutHeight, generalHeight)
        XCTAssertNotEqual(fileManagersHeight, aboutHeight)

        // Smart Accessibility CTA: visible when untrusted, hidden when already trusted
        controller.updateAccessibilityStatus(isTrusted: false)
        XCTAssertFalse(controller.isAccessibilityTrusted)
        XCTAssertFalse(controller.isRequestAccessibilityButtonHidden)

        controller.updateAccessibilityStatus(isTrusted: true)
        XCTAssertTrue(controller.isAccessibilityTrusted)
        XCTAssertTrue(controller.isRequestAccessibilityButtonHidden)

        let statuses = [
            ProviderStatusSummary(kind: .finder, isInstalled: true, isRunning: true, isEnabled: true, openFolderCount: 4),
            ProviderStatusSummary(kind: .bloom, isInstalled: false, isRunning: false, isEnabled: false, openFolderCount: 0),
            ProviderStatusSummary(kind: .qspace, isInstalled: true, isRunning: true, isEnabled: true, openFolderCount: 2)
        ]
        controller.updateProviderStatuses(statuses)
        XCTAssertEqual(controller.providerStatuses.count, 3)

        // Test Favorites empty-state overlay & add / move up / move down / remove synced to FOSSettings
        controller.selectTab(.favorites)
        XCTAssertTrue(controller.isFavoritesEmptyStateVisible)

        controller.addFavoritePath("/tmp/fos-fav-a")
        XCTAssertFalse(controller.isFavoritesEmptyStateVisible)
        controller.addFavoritePath("/tmp/fos-fav-b")
        controller.addFavoritePath("/tmp/fos-fav-c")
        XCTAssertEqual(settings.favoritePaths, ["/tmp/fos-fav-a", "/tmp/fos-fav-b", "/tmp/fos-fav-c"])

        // Favorites rows use the inset selection row view, and +/− / ↑↓ segments track the selection.
        XCTAssertTrue(controller.favoritesTable.rowView(atRow: 0, makeIfNecessary: true) is PrefsInsetTableRowView)
        controller.selectFavoriteRow(-1)
        XCTAssertFalse(controller.isRemoveFavoriteEnabled)
        XCTAssertFalse(controller.isMoveFavoriteUpEnabled)
        XCTAssertFalse(controller.isMoveFavoriteDownEnabled)
        controller.selectFavoriteRow(0)
        XCTAssertTrue(controller.isRemoveFavoriteEnabled)
        XCTAssertFalse(controller.isMoveFavoriteUpEnabled)
        XCTAssertTrue(controller.isMoveFavoriteDownEnabled)

        // Select row 2 ("/tmp/fos-fav-c") and move up -> row 1
        controller.selectFavoriteRow(2)
        controller.moveSelectedFavoriteUp()
        XCTAssertEqual(settings.favoritePaths, ["/tmp/fos-fav-a", "/tmp/fos-fav-c", "/tmp/fos-fav-b"])

        // Move down -> back to row 2
        controller.moveSelectedFavoriteDown()
        XCTAssertEqual(settings.favoritePaths, ["/tmp/fos-fav-a", "/tmp/fos-fav-b", "/tmp/fos-fav-c"])

        // Remove all rows -> empty state returns cleanly
        controller.removeSelectedFavorite()
        XCTAssertEqual(settings.favoritePaths, ["/tmp/fos-fav-a", "/tmp/fos-fav-b"])
        controller.selectFavoriteRow(1)
        controller.removeSelectedFavorite()
        controller.selectFavoriteRow(0)
        controller.removeSelectedFavorite()
        XCTAssertTrue(settings.favoritePaths.isEmpty)
        XCTAssertTrue(controller.isFavoritesEmptyStateVisible)

        // Verify external settings mutations sync without crashing
        settings.isEnabled = false
        settings.barWidthMode = .wide
        settings.barVerticalOffset = 14
        settings.maxVisibleRows = 12
        settings.showFavorites = false
        controller.syncAllControlsFromSettings()
        XCTAssertFalse(settings.isEnabled)
        XCTAssertEqual(settings.barWidthMode, .wide)
        XCTAssertEqual(settings.barVerticalOffset, 14)
        XCTAssertEqual(settings.maxVisibleRows, 12)
    }

    // MARK: - 5. Design System Primitives & Preferences Controls Tests

    func testDesignSystemPrimitivesAppearanceRefresh() {
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        defer { hostWindow.close() }
        guard let contentView = hostWindow.contentView else {
            XCTFail("Expected hostWindow contentView")
            return
        }

        // 1. FOSGlassSurfaceView adapts border & glaze across Dark <-> Light and invokes callback
        let glass = FOSGlassSurfaceView(cornerRadius: FOSTheme.panelCornerRadius, material: .popover)
        glass.frame = NSRect(x: 0, y: 0, width: 320, height: 120)
        var appearanceCallbackCount = 0
        glass.onEffectiveAppearanceChanged = { appearanceCallbackCount += 1 }
        contentView.addSubview(glass)

        func borderColor(of glassView: FOSGlassSurfaceView) -> CGColor? {
            glassView.subviews.first(where: { ($0.layer?.borderWidth ?? 0) > 0 })?.layer?.borderColor
        }

        hostWindow.appearance = NSAppearance(named: .darkAqua)
        glass.viewDidChangeEffectiveAppearance()
        let darkGlassBorder = borderColor(of: glass)

        hostWindow.appearance = NSAppearance(named: .aqua)
        glass.viewDidChangeEffectiveAppearance()
        let lightGlassBorder = borderColor(of: glass)

        XCTAssertNotNil(darkGlassBorder)
        XCTAssertNotNil(lightGlassBorder)
        XCTAssertNotEqual(darkGlassBorder, lightGlassBorder)
        XCTAssertGreaterThanOrEqual(appearanceCallbackCount, 2)

        // 2. FOSKeycapView across sizes, emphasis, and appearance switches
        let keycap = FOSKeycapView(text: "⌘1", size: .regular)
        contentView.addSubview(keycap)
        keycap.setText("⌘2", isEmphasized: true)
        XCTAssertEqual(keycap.text, "⌘2")
        XCTAssertTrue(keycap.isEmphasized)
        hostWindow.appearance = NSAppearance(named: .darkAqua)
        keycap.viewDidChangeEffectiveAppearance()
        hostWindow.appearance = NSAppearance(named: .aqua)
        keycap.viewDidChangeEffectiveAppearance()

        let miniKeycap = FOSKeycapView(text: "Esc", size: .mini)
        XCTAssertEqual(miniKeycap.size, .compact)

        // 3. FOSSourceBadgeView reuses subviews cleanly across reconfigurations (zero subview churn)
        let badge = FOSSourceBadgeView(kind: .finder, isActive: false)
        contentView.addSubview(badge)
        let initialSubviewCount = badge.subviews.count
        for kind in FileManagerKind.allCases {
            badge.configure(kind: kind, isActive: true, isOnSelectedRow: true)
            XCTAssertEqual(badge.kind, kind)
            XCTAssertTrue(badge.isActive)
            XCTAssertTrue(badge.isOnSelectedRow)
            XCTAssertEqual(badge.subviews.count, initialSubviewCount)
        }
        hostWindow.appearance = NSAppearance(named: .darkAqua)
        badge.viewDidChangeEffectiveAppearance()
        let darkBadgeFill = badge.layer?.backgroundColor
        hostWindow.appearance = NSAppearance(named: .aqua)
        badge.viewDidChangeEffectiveAppearance()
        let lightBadgeFill = badge.layer?.backgroundColor
        XCTAssertNotNil(darkBadgeFill)
        XCTAssertNotNil(lightBadgeFill)
        XCTAssertNotEqual(darkBadgeFill, lightBadgeFill)

        // 4. FOSStatusChipView tones and appearance switches
        let chip = FOSStatusChipView(text: "运行中 · 3 个文件夹", tone: .success, showDot: true)
        contentView.addSubview(chip)
        XCTAssertEqual(chip.tone, .success)
        chip.update(text: "未授权", tone: .warning, symbolName: "exclamationmark.triangle.fill")
        XCTAssertEqual(chip.text, "未授权")
        XCTAssertEqual(chip.tone, .warning)

        hostWindow.appearance = NSAppearance(named: .darkAqua)
        chip.viewDidChangeEffectiveAppearance()
        let darkChipFill = chip.layer?.backgroundColor
        hostWindow.appearance = NSAppearance(named: .aqua)
        chip.viewDidChangeEffectiveAppearance()
        let lightChipFill = chip.layer?.backgroundColor
        XCTAssertNotNil(darkChipFill)
        XCTAssertNotNil(lightChipFill)
        XCTAssertNotEqual(darkChipFill, lightChipFill)

        // 5. FOSSymbolSquircleView intrinsic size & appearance refresh
        let squircle = FOSSymbolSquircleView(symbolName: "bolt.fill", tintColor: .systemBlue)
        contentView.addSubview(squircle)
        XCTAssertEqual(squircle.intrinsicContentSize, NSSize(width: 26, height: 26))
        squircle.configure(symbolName: "command", tintColor: .systemPurple)
        hostWindow.appearance = NSAppearance(named: .darkAqua)
        squircle.viewDidChangeEffectiveAppearance()
        hostWindow.appearance = NSAppearance(named: .aqua)
        squircle.viewDidChangeEffectiveAppearance()
        XCTAssertNotNil(squircle.layer?.borderColor)

        // 6. FOSSettingsCardView adapts border & Light/Dark shadow cleanly
        let card = FOSSettingsCardView()
        card.setRows([NSView(), NSView()], dividerLeadingInset: 52)
        contentView.addSubview(card)
        hostWindow.appearance = NSAppearance(named: .darkAqua)
        card.viewDidChangeEffectiveAppearance()
        XCTAssertEqual(card.layer?.shadowOpacity, 0)
        hostWindow.appearance = NSAppearance(named: .aqua)
        card.viewDidChangeEffectiveAppearance()
        XCTAssertEqual(card.layer?.shadowOpacity, 1.0)
    }

    func testHotkeyRecorderButtonKeycapsRecordingAndAppearance() {
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 120),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        defer { hostWindow.close() }

        let recorder = HotkeyRecorderButton()
        hostWindow.contentView?.addSubview(recorder)
        NSLayoutConstraint.activate([
            recorder.leadingAnchor.constraint(equalTo: hostWindow.contentView!.leadingAnchor, constant: 16),
            recorder.topAnchor.constraint(equalTo: hostWindow.contentView!.topAnchor, constant: 16)
        ])
        hostWindow.layoutIfNeeded()

        XCTAssertEqual(recorder.displayedKeycapTexts, ["⌃", "⌥", "G"])
        XCTAssertFalse(recorder.isRecording)
        XCTAssertFalse(recorder.hasAmbiguousLayout, "HotkeyRecorderButton should have zero layout ambiguity when idle")
        XCTAssertLessThan(recorder.frame.width, 80, "Recorder capsule should hug its three neutral keycaps (got \(recorder.frame.width))")
        XCTAssertEqual(recorder.frame.height, HotkeyRecorderButton.controlHeight)

        var recordedHotkeys: [ActivationHotkey] = []
        recorder.onHotkeyRecorded = { recordedHotkeys.append($0) }

        // Enter recording mode and verify Escape cancels cleanly
        recorder.beginRecording()
        hostWindow.layoutIfNeeded()
        XCTAssertTrue(recorder.isRecording)
        XCTAssertFalse(recorder.hasAmbiguousLayout, "HotkeyRecorderButton should have zero layout ambiguity while recording")
        if let escEvent = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: hostWindow.windowNumber,
            context: nil,
            characters: "\u{1B}",
            charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false,
            keyCode: UInt16(kVK_Escape)
        ) {
            recorder.keyDown(with: escEvent)
            XCTAssertFalse(recorder.isRecording)
            XCTAssertTrue(recordedHotkeys.isEmpty)
        } else {
            XCTFail("Failed to construct synthetic Escape event")
        }

        // Re-enter recording mode, ignore modifier-only key, then capture ⇧⌘K
        recorder.beginRecording()
        if let modifierOnly = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: hostWindow.windowNumber,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: UInt16(kVK_Command)
        ) {
            recorder.keyDown(with: modifierOnly)
            XCTAssertTrue(recorder.isRecording)
        }

        if let combo = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command, .shift],
            timestamp: 0,
            windowNumber: hostWindow.windowNumber,
            context: nil,
            characters: "K",
            charactersIgnoringModifiers: "k",
            isARepeat: false,
            keyCode: UInt16(kVK_ANSI_K)
        ) {
            recorder.keyDown(with: combo)
            XCTAssertFalse(recorder.isRecording)
            XCTAssertEqual(recordedHotkeys.count, 1)
            XCTAssertEqual(recorder.displayedKeycapTexts, ["⇧", "⌘", "K"])
        } else {
            XCTFail("Failed to construct synthetic Shift+Cmd+K event")
        }

        // Appearance refresh adapts border/background cleanly
        hostWindow.appearance = NSAppearance(named: .darkAqua)
        recorder.viewDidChangeEffectiveAppearance()
        let darkFill = recorder.layer?.backgroundColor
        hostWindow.appearance = NSAppearance(named: .aqua)
        recorder.viewDidChangeEffectiveAppearance()
        let lightFill = recorder.layer?.backgroundColor
        XCTAssertNotNil(darkFill)
        XCTAssertNotNil(lightFill)
        XCTAssertNotEqual(darkFill, lightFill)
    }

    func testFileManagerAndFavoriteRowAppearanceAndCallbacks() {
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 160),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        defer { hostWindow.close() }

        let fmRow = FileManagerPreferenceRowView(kind: .qspace)
        hostWindow.contentView?.addSubview(fmRow)
        NSLayoutConstraint.activate([
            fmRow.topAnchor.constraint(equalTo: hostWindow.contentView!.topAnchor),
            fmRow.leadingAnchor.constraint(equalTo: hostWindow.contentView!.leadingAnchor),
            fmRow.trailingAnchor.constraint(equalTo: hostWindow.contentView!.trailingAnchor)
        ])
        var toggledValues: [Bool] = []
        fmRow.onToggleChanged = { toggledValues.append($0) }

        fmRow.update(status: ProviderStatusSummary(kind: .qspace, isInstalled: true, isRunning: true, isEnabled: true, openFolderCount: 5))
        hostWindow.layoutIfNeeded()
        XCTAssertEqual(fmRow.toggleSwitch.state, .on)
        XCTAssertFalse(fmRow.hasAmbiguousLayout, "FileManagerPreferenceRowView should have zero layout ambiguity")
        XCTAssertLessThan(
            fmRow.statusChip.frame.width,
            150,
            "QSpace statusChip should stay compact beside 'QSpace' and never stretch to bundle ID width (got \(fmRow.statusChip.frame.width))"
        )

        fmRow.update(status: ProviderStatusSummary(kind: .qspace, isInstalled: false, isRunning: false, isEnabled: false, openFolderCount: 0))
        hostWindow.layoutIfNeeded()
        XCTAssertEqual(fmRow.toggleSwitch.state, .off)

        // Toggle Light <-> Dark cleanly without stale CGColor crashes
        hostWindow.appearance = NSAppearance(named: .darkAqua)
        fmRow.viewDidChangeEffectiveAppearance()
        hostWindow.appearance = NSAppearance(named: .aqua)
        fmRow.viewDidChangeEffectiveAppearance()

        // FavoriteFolderRowView configures path, handles emphasis & reuse cleanly
        let favRow = FavoriteFolderRowView()
        hostWindow.contentView?.addSubview(favRow)
        favRow.configure(path: "/tmp/fos-sample-dir", isLastRow: false)
        XCTAssertEqual(favRow.currentPath, "/tmp/fos-sample-dir")
        favRow.backgroundStyle = .emphasized
        favRow.backgroundStyle = .normal
        favRow.prepareForReuse()
        XCTAssertNil(favRow.onRemove)
        XCTAssertNil(favRow.onRevealInFinder)
    }

    func testPreferencesComponentsGroupBoxIconTileBadgeAndKeycap() {
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        defer { hostWindow.close() }
        guard let contentView = hostWindow.contentView else {
            XCTFail("Expected hostWindow contentView")
            return
        }

        // Grouped form box: N rows -> N-1 hairline separators aligned to the text column, no drop shadow.
        let group = PrefsGroupBoxView()
        let rows = (0..<3).map { index in
            PreferencesSettingRowView(
                symbolName: "bolt.fill",
                symbolTint: .systemBlue,
                title: "Row \(index)",
                subtitle: "Subtitle",
                control: NSSwitch()
            )
        }
        group.setRows(rows)
        contentView.addSubview(group)
        NSLayoutConstraint.activate([
            group.topAnchor.constraint(equalTo: contentView.topAnchor, constant: 10),
            group.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 20),
            group.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -20)
        ])
        hostWindow.layoutIfNeeded()
        XCTAssertEqual(group.separators.count, 2)
        XCTAssertEqual(group.frame.height, PrefsStyle.rowHeight * 3, accuracy: 0.5)
        for separator in group.separators {
            XCTAssertEqual(separator.frame.minX, PrefsStyle.textColumnInset, accuracy: 0.5)
        }
        XCTAssertEqual(rows[0].titleLabel.font?.pointSize, 13)
        XCTAssertEqual(rows[0].subtitleLabel?.font?.pointSize, 11)
        XCTAssertEqual(rows[0].iconTile?.intrinsicContentSize, NSSize(width: 22, height: 22))
        XCTAssertFalse(group.hasAmbiguousLayout)
        XCTAssertEqual(group.layer?.shadowOpacity ?? 0, 0)

        hostWindow.appearance = NSAppearance(named: .darkAqua)
        group.viewDidChangeEffectiveAppearance()
        let darkFill = group.layer?.backgroundColor
        hostWindow.appearance = NSAppearance(named: .aqua)
        group.viewDidChangeEffectiveAppearance()
        let lightFill = group.layer?.backgroundColor
        XCTAssertNotNil(darkFill)
        XCTAssertNotEqual(darkFill, lightFill)

        // Single-line rows tighten to the compact rhythm.
        let compactRow = PreferencesSettingRowView(title: "Compact", control: NSSwitch())
        XCTAssertNil(compactRow.iconTile)
        XCTAssertEqual(compactRow.fittingSize.height, PrefsStyle.compactRowHeight, accuracy: 0.5)

        // Status badge: tone changes recolour cleanly across appearances; indicator can be hidden.
        let badge = PrefsStatusBadgeView(text: "运行中 · 4 个文件夹", tone: .success)
        contentView.addSubview(badge)
        badge.update(text: "未授权", tone: .warning)
        XCTAssertEqual(badge.text, "未授权")
        XCTAssertEqual(badge.tone, .warning)
        XCTAssertEqual(badge.accessibilityLabel(), "未授权")
        hostWindow.appearance = NSAppearance(named: .darkAqua)
        badge.viewDidChangeEffectiveAppearance()
        let darkBadge = badge.layer?.backgroundColor
        hostWindow.appearance = NSAppearance(named: .aqua)
        badge.viewDidChangeEffectiveAppearance()
        XCTAssertNotEqual(darkBadge, badge.layer?.backgroundColor)
        badge.hidesIndicator = true
        XCTAssertLessThan(badge.fittingSize.width, 60)

        // Neutral keycaps: square for glyphs, wider for words.
        let glyphCap = PrefsKeycapView(text: "⌘")
        let wordCap = PrefsKeycapView(text: "esc")
        XCTAssertEqual(glyphCap.intrinsicContentSize, NSSize(width: 17, height: 17))
        XCTAssertGreaterThan(wordCap.intrinsicContentSize.width, 17)

        // Inset selection row view only reports emphasized interior when selected + emphasized.
        let rowView = PrefsInsetTableRowView()
        rowView.isSelected = true
        rowView.isEmphasized = false
        XCTAssertEqual(rowView.interiorBackgroundStyle, .normal)
        rowView.isEmphasized = true
        XCTAssertEqual(rowView.interiorBackgroundStyle, .emphasized)
    }

    // MARK: - 6. Memory & Idle Reclamation Tests

    func testQuickJumpBarControllerLazyMaterializationAndIdleReclamation() async {
        let controller = QuickJumpBarController(
            settings: settings,
            screensProvider: { [CGRect(x: 0, y: 0, width: 1440, height: 900)] },
            accessibilityTrustProvider: { true },
            idleReclaimDelay: 0.08
        )
        defer { controller.reclaimIdleResources() }

        // Starts unmaterialized: zero NSPanel / CoreAnimation overhead at init.
        XCTAssertFalse(controller.isPanelLoaded)

        // Updating pure-Swift state while hidden must NOT materialize the floating panel.
        controller.updateFavoritePaths(["/Users/test/code/fos"])
        controller.updateEntries(makeSampleEntries())
        controller.setLoading(false)
        controller.setStatusMessage(nil, isError: false)
        controller.hide()
        XCTAssertFalse(controller.isPanelLoaded)

        // Offscreen pre-warm materializes the lean panel without showing it or allocating fieldEditor.
        controller.prewarmOffscreen()
        XCTAssertTrue(controller.isPanelLoaded)
        XCTAssertFalse(controller.isVisible)
        XCTAssertNil(controller.panel.fieldEditor(false, for: controller.viewController.searchField))

        // Showing a dialog displays instantaneously at alphaValue == 1.0 with preserved state.
        controller.show(attachedTo: makeDialog(), entries: makeSampleEntries(), query: "")
        XCTAssertTrue(controller.isPanelLoaded)
        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(controller.panel.alphaValue, 1.0, accuracy: 0.001)
        XCTAssertEqual(controller.displayedEntries.count, 4)

        // Populate >16 entries in FolderIconCache to verify idle maintenance trims to <= 16.
        for i in 0..<20 {
            _ = FolderIconCache.shared.icon(forPath: "/nonexistent/fos-trim-\(i)", size: NSSize(width: 24, height: 24))
        }
        XCTAssertGreaterThan(FolderIconCache.shared.cachedCount, 16)

        // Hiding keeps the lean panel warm in RAM for rapid reopen, then detaches the WindowServer
        // NSPanel backing & clears transient folder caches on idle maintenance while keeping VC warm.
        controller.hide()
        XCTAssertFalse(controller.isVisible)
        XCTAssertTrue(controller.isPanelLoaded, "Lean panel should stay warm immediately after hide")
        try? await Task.sleep(nanoseconds: 220_000_000)
        XCTAssertFalse(controller.isPanelLoaded, "Idle maintenance should detach hidden NSPanel backing to reclaim WindowServer RAM")
        XCTAssertTrue(controller.isViewControllerLoaded, "Idle maintenance keeps pooled viewController warm for fast re-attach")
        XCTAssertEqual(FolderIconCache.shared.cachedCount, 0)

        // Explicit sleep reclamation tears down both panel and viewController & clears all caches.
        controller.reclaimIdleResources()
        XCTAssertFalse(controller.isPanelLoaded, "reclaimIdleResources must release panel on system/screen sleep")
        XCTAssertFalse(controller.isViewControllerLoaded, "reclaimIdleResources must release viewController on system/screen sleep")
        XCTAssertEqual(FolderIconCache.shared.cachedCount, 0)
        XCTAssertEqual(AppIconCache.shared.cachedCount, 0)

        // Re-showing re-materializes seamlessly with preserved pre-warmed entries.
        controller.show(attachedTo: makeDialog(windowNumber: 99), entries: makeSampleEntries(), query: "fos")
        XCTAssertTrue(controller.isPanelLoaded)
        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(controller.currentQuery, "fos")
    }

    func testPreferencesWindowControllerLazyMaterializationAndFullTeardownOnClose() {
        let controller = PreferencesWindowController(
            settings: settings,
            notificationCenter: notificationCenter
        )

        // Zero NSWindow / NSToolbar / NSView allocation at init.
        XCTAssertFalse(controller.isWindowMaterialized)

        // Background status pushes while Preferences is closed must NOT materialize the window.
        controller.updateAccessibilityStatus(isTrusted: true)
        controller.updateProviderStatuses([
            ProviderStatusSummary(kind: .finder, isInstalled: true, isRunning: true, isEnabled: true, openFolderCount: 2)
        ])
        XCTAssertFalse(controller.isWindowMaterialized)

        // Opening materializes window with latest pushed status intact.
        controller.selectTab(.fileManagers)
        XCTAssertTrue(controller.isWindowMaterialized)
        XCTAssertTrue(controller.isAccessibilityTrusted)
        XCTAssertEqual(controller.providerStatuses.first?.openFolderCount, 2)

        // Closing tears down NSWindow and view subtrees completely.
        controller.closePreferences()
        XCTAssertFalse(controller.isWindowMaterialized)

        // Re-opening cleanly re-materializes at preserved tab.
        let reopenedWindow = controller.window
        XCTAssertNotNil(reopenedWindow)
        XCTAssertTrue(controller.isWindowMaterialized)
        XCTAssertEqual(controller.selectedTab, .fileManagers)
        controller.closePreferences()
        XCTAssertFalse(controller.isWindowMaterialized)
    }

    func testStatusBarControllerLazyMenuConstructionAndIdleCleanupOnClose() {
        let statusBar = StatusBarController(settings: settings)
        defer { statusBar.teardown() }

        statusBar.setup()
        XCTAssertNotNil(statusBar.statusItem)
        XCTAssertFalse(statusBar.isMenuMaterialized, "Menu items should stay deferred at launch until opened")

        statusBar.update(
            isEnabled: true,
            isAccessibilityTrusted: true,
            activeDialog: nil,
            providerStatuses: [
                ProviderStatusSummary(kind: .finder, isInstalled: true, isRunning: true, isEnabled: true, openFolderCount: 1)
            ]
        )
        statusBar.updateOpenFolders([
            FolderEntry(url: URL(fileURLWithPath: "/tmp", isDirectory: true), source: .finder)
        ])
        XCTAssertFalse(statusBar.isMenuMaterialized, "Idle state updates must not eagerly rebuild closed menu")

        // Opening materializes items; closing immediately releases them.
        let openedMenu = statusBar.menu
        XCTAssertTrue(statusBar.isMenuMaterialized)
        XCTAssertFalse(openedMenu.items.isEmpty)

        statusBar.menuDidClose(openedMenu)
        XCTAssertFalse(statusBar.isMenuMaterialized, "Closing status menu must release item icons for idle")
    }

    func testIconCachesRasterizeToCompactBitmapsAndEnforceStrictCaps() {
        let folderCache = FolderIconCache()
        XCTAssertLessThanOrEqual(folderCache.maxEntries, 24)

        let tmpIcon = folderCache.icon(forPath: "/tmp", size: NSSize(width: 24, height: 24))
        XCTAssertEqual(tmpIcon.representations.count, 1)
        if let bitmap = tmpIcon.representations.first as? NSBitmapImageRep {
            XCTAssertLessThanOrEqual(bitmap.pixelsWide, 48, "24pt folder icon must be rasterized to <= 48px (never 1024px)")
            XCTAssertLessThanOrEqual(bitmap.pixelsHigh, 48)
        } else {
            XCTFail("Expected rasterized NSBitmapImageRep from FolderIconCache")
        }

        // Insert more than maxEntries distinct keys and verify strict cap.
        for i in 0..<(folderCache.maxEntries + 15) {
            _ = folderCache.icon(forPath: "/nonexistent/fos-cap-\(i)", size: NSSize(width: 24, height: 24))
        }
        XCTAssertLessThanOrEqual(folderCache.cachedCount, folderCache.maxEntries)
        folderCache.clear()
        XCTAssertEqual(folderCache.cachedCount, 0)

        // AppIconCache rasterizes source icons to exact @2x dimensions.
        let appCache = AppIconCache()
        let finderIcon = appCache.sourceIcon(for: .finder, side: 16)
        XCTAssertEqual(finderIcon.representations.count, 1)
        if let bitmap = finderIcon.representations.first as? NSBitmapImageRep {
            XCTAssertLessThanOrEqual(bitmap.pixelsWide, 32)
            XCTAssertLessThanOrEqual(bitmap.pixelsHigh, 32)
        }
        appCache.clear()
        XCTAssertEqual(appCache.cachedCount, 0)

        // FOSTheme.appIconImage() rasterizes down to <= 256px (never retaining 1024x1024 icns bitmaps).
        let aboutIcon = FOSTheme.appIconImage()
        if let bitmap = aboutIcon.representations.first as? NSBitmapImageRep {
            XCTAssertLessThanOrEqual(bitmap.pixelsWide, 256)
            XCTAssertLessThanOrEqual(bitmap.pixelsHigh, 256)
        }
    }
}
