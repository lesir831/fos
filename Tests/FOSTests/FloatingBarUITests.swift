import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import QuartzCore
import XCTest
@testable import FOS

@MainActor
final class FloatingBarUITests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var notificationCenter: NotificationCenter!
    private var settings: FOSSettings!

    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
        suiteName = "net.lesir.fos.floatingbar.uitests.\(UUID().uuidString)"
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

    // MARK: - Fixtures

    private func makeDialog(
        frame: CGRect = CGRect(x: 320, y: 380, width: 680, height: 420),
        kind: DialogKind = .open,
        appName: String? = "TextEdit",
        windowNumber: CGWindowID = 101
    ) -> OpenSaveDialogInfo {
        OpenSaveDialogInfo(
            pid: 7001,
            hostAppPID: 7001,
            appBundleID: "com.apple.TextEdit",
            appName: appName,
            dialogKind: kind,
            frame: frame,
            windowNumber: windowNumber,
            title: kind == .save ? "Save" : "Open",
            isSheet: false,
            isPowerboxPanel: false
        )
    }

    private func makeEntries(count: Int = 4) -> [ScoredFolderEntry] {
        let baseEntries: [FolderEntry] = [
            FolderEntry(
                url: URL(fileURLWithPath: "/Users/test/code/fos"),
                source: .finder,
                isActive: true,
                rank: 0,
                secondarySources: [.bloom, .qspace]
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

        if count <= baseEntries.count {
            return Array(baseEntries.prefix(count)).map { ScoredFolderEntry(entry: $0, score: 0) }
        }

        var result = baseEntries
        for idx in baseEntries.count..<count {
            result.append(
                FolderEntry(
                    url: URL(fileURLWithPath: "/Users/test/Projects/folder-\(idx)"),
                    source: .finder,
                    isActive: false,
                    rank: idx
                )
            )
        }
        return result.map { ScoredFolderEntry(entry: $0, score: 0) }
    }

    private func makeController(
        accessibilityTrusted: Bool = true,
        screen: CGRect = CGRect(x: 0, y: 0, width: 1440, height: 900)
    ) -> QuickJumpBarController {
        QuickJumpBarController(
            settings: settings,
            screensProvider: { [screen] },
            accessibilityTrustProvider: { accessibilityTrusted }
        )
    }

    // MARK: - 1. Transparent Zero-TextKit Search Input (P0 Dark Mode Search Box Fix)

    func testTransparentFieldEditorEliminatesOpaqueBackgroundInLightAndDarkMode() {
        let controller = makeController()
        defer { controller.hide() }

        let searchField = controller.viewController.searchField
        XCTAssertFalse(searchField.isBordered)
        XCTAssertFalse(searchField.isBezeled)
        XCTAssertFalse(searchField.drawsBackground)
        XCTAssertEqual(searchField.backgroundColor, .clear)
        XCTAssertEqual(searchField.focusRingType, .none)
        XCTAssertEqual(searchField.identifier, NSUserInterfaceItemIdentifier("FOSQuickJumpSearchField"))
        XCTAssertNil(controller.panel.fieldEditor(false, for: searchField))

        // Focus search field in Dark Mode and verify zero NSTextView field editor is created and
        // background remains strictly transparent.
        controller.panel.appearance = NSAppearance(named: .darkAqua)
        controller.show(attachedTo: makeDialog(), entries: makeEntries(), query: "fos")
        controller.focusSearchField()
        controller.panel.layoutIfNeeded()

        XCTAssertTrue(controller.panel.firstResponder === searchField)
        XCTAssertNil(controller.panel.fieldEditor(false, for: searchField))
        XCTAssertFalse(searchField.drawsBackground)
        XCTAssertEqual(searchField.backgroundColor, .clear)
        XCTAssertEqual(searchField.layer?.backgroundColor?.alpha ?? 0, 0, accuracy: 0.001)

        // Toggle to Light Mode and ensure transparency persists.
        controller.panel.appearance = NSAppearance(named: .aqua)
        searchField.viewDidChangeEffectiveAppearance()
        XCTAssertFalse(searchField.drawsBackground)
        XCTAssertEqual(searchField.backgroundColor, .clear)
        XCTAssertEqual(searchField.layer?.backgroundColor?.alpha ?? 0, 0, accuracy: 0.001)
    }

    // MARK: - 2. Quiet Fuzzy Highlight (accent semibold glyphs, no box, no underline, any selection state)

    func testFuzzyHighlightIsAccentSemiboldWithoutBoxOrUnderlineAcrossSelectionAndAppearance() {
        let matcher = FuzzyMatcher()
        let entry = FolderEntry(
            url: URL(fileURLWithPath: "/Users/test/code/fos"),
            source: .finder,
            isActive: true
        )
        guard let scored = matcher.score(entry: entry, query: "fos") else {
            XCTFail("Expected FuzzyMatcher to match 'fos'")
            return
        }
        XCTAssertFalse(scored.displayNameMatchedRanges.isEmpty)
        XCTAssertFalse(scored.abbreviatedPathMatchedRanges.isEmpty)

        let cell = FolderCellView(frame: NSRect(x: 0, y: 0, width: 520, height: FOSTheme.rowHeight))

        func assertQuietMatch(_ attributed: NSAttributedString, highlightFont: NSFont, baseFont: NSFont, context: String) {
            let range = (attributed.string as NSString).range(of: "fos", options: .backwards)
            XCTAssertNotEqual(range.location, NSNotFound, context)
            guard range.location != NSNotFound else { return }
            XCTAssertNil(attributed.attribute(.backgroundColor, at: range.location, effectiveRange: nil), "box: \(context)")
            XCTAssertNil(attributed.attribute(.underlineStyle, at: range.location, effectiveRange: nil), "underline: \(context)")
            XCTAssertEqual(attributed.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont, highlightFont, context)
            XCTAssertNotNil(attributed.attribute(.foregroundColor, at: range.location, effectiveRange: nil), context)
            if range.location > 0 {
                XCTAssertEqual(attributed.attribute(.font, at: 0, effectiveRange: nil) as? NSFont, baseFont, context)
            }
        }

        for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
            cell.appearance = NSAppearance(named: appearanceName)
            cell.configure(with: scored, rowIndex: 0, isFavorite: false, isSelected: false, isHovered: false)
            assertQuietMatch(cell.renderedTitleAttributedString, highlightFont: FOSTheme.rowTitleHighlightFont, baseFont: FOSTheme.rowTitleFont, context: "title unselected \(appearanceName.rawValue)")
            assertQuietMatch(cell.renderedPathAttributedString, highlightFont: FOSTheme.rowPathHighlightFont, baseFont: FOSTheme.rowPathFont, context: "path unselected \(appearanceName.rawValue)")

            cell.setRowInteractiveState(isSelected: true, isHovered: false, animated: false)
            assertQuietMatch(cell.renderedTitleAttributedString, highlightFont: FOSTheme.rowTitleHighlightFont, baseFont: FOSTheme.rowTitleFont, context: "title selected \(appearanceName.rawValue)")
            assertQuietMatch(cell.renderedPathAttributedString, highlightFont: FOSTheme.rowPathHighlightFont, baseFont: FOSTheme.rowPathFont, context: "path selected \(appearanceName.rawValue)")

            cell.viewDidChangeEffectiveAppearance()
            assertQuietMatch(cell.renderedTitleAttributedString, highlightFont: FOSTheme.rowTitleHighlightFont, baseFont: FOSTheme.rowTitleFont, context: "title refresh \(appearanceName.rawValue)")
            cell.setRowInteractiveState(isSelected: false, isHovered: false, animated: false)
        }

        // Typography: medium (not bold) 13pt titles, regular 11.5pt paths, light 18pt search text.
        XCTAssertEqual(FOSTheme.rowTitleFont.pointSize, 13)
        XCTAssertEqual(FOSTheme.rowPathFont.pointSize, 11.5)
        XCTAssertEqual(FOSTheme.searchFieldFont.pointSize, 18)

        // Match accent stays legible on the tinted selection: lifted toward white in Dark, deeper in Light.
        func resolvedLuminance(_ color: NSColor, _ name: NSAppearance.Name) -> CGFloat {
            var result: CGFloat = 0
            NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
                if let c = color.usingColorSpace(.sRGB) {
                    result = 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent
                }
            }
            return result
        }
        XCTAssertGreaterThan(
            resolvedLuminance(FOSTheme.matchEmphasisColor, .darkAqua),
            resolvedLuminance(FOSTheme.matchEmphasisColor, .aqua)
        )
    }

    // MARK: - 3. Persistent 34pt Footer, Dialog Context & Zero Height Jitter on Status/Error Toast

    func testPersistentFooterBarZeroHeightJitterOnStatusAndErrorToasts() {
        XCTAssertEqual(FOSTheme.footerBarHeight, 34)
        XCTAssertEqual(FOSTheme.statusToastHeight, 0)

        let controller = makeController()
        defer { controller.hide() }

        controller.show(attachedTo: makeDialog(), entries: makeEntries(count: 4), query: "")
        controller.panel.layoutIfNeeded()

        let footer = controller.viewController.footerView
        XCTAssertEqual(footer.frame.height, 34, accuracy: 0.5)
        XCTAssertFalse(footer.isShowingStatusToast)
        XCTAssertEqual(footer.dialogContextText, "打开 · TextEdit")
        XCTAssertFalse(footer.isHintsContainerHidden)
        XCTAssertTrue(footer.isToastContainerHidden)

        let baselinePreferredHeight = controller.viewController.preferredBarHeight(maxVisibleRows: settings.maxVisibleRows)
        let baselinePanelHeight = controller.panel.frame.height

        // Info status toast cross-fades in place inside the footer with ZERO height jitter.
        controller.setStatusMessage("正在跳转至 fos…", isError: false)
        controller.panel.layoutIfNeeded()
        XCTAssertTrue(footer.isShowingStatusToast)
        XCTAssertEqual(footer.toastText, "正在跳转至 fos…")
        XCTAssertEqual(footer.toastTone, .accent)
        XCTAssertEqual(controller.viewController.preferredBarHeight(maxVisibleRows: settings.maxVisibleRows), baselinePreferredHeight)
        XCTAssertEqual(controller.panel.frame.height, baselinePanelHeight)
        XCTAssertEqual(footer.frame.height, 34, accuracy: 0.5)

        // Error status toast renders with error tone and ZERO height jitter.
        controller.setStatusMessage("辅助功能跳转超时，请重试", isError: true)
        controller.panel.layoutIfNeeded()
        XCTAssertTrue(footer.isShowingStatusToast)
        XCTAssertTrue(controller.viewController.statusIsError)
        XCTAssertEqual(footer.toastTone, .error)
        XCTAssertEqual(controller.viewController.preferredBarHeight(maxVisibleRows: settings.maxVisibleRows), baselinePreferredHeight)
        XCTAssertEqual(controller.panel.frame.height, baselinePanelHeight)

        // Clearing status message restores context + hints with ZERO height jitter.
        controller.setStatusMessage(nil, isError: false)
        controller.panel.layoutIfNeeded()
        XCTAssertFalse(footer.isShowingStatusToast)
        XCTAssertEqual(footer.toastTone, .neutral)
        XCTAssertEqual(controller.viewController.preferredBarHeight(maxVisibleRows: settings.maxVisibleRows), baselinePreferredHeight)
        XCTAssertEqual(controller.panel.frame.height, baselinePanelHeight)

        // Dialog context updates live and clears cleanly.
        controller.updatePosition(for: makeDialog(kind: .save, appName: "Preview"))
        XCTAssertEqual(footer.dialogContextText, "保存 · Preview")
        controller.viewController.updateDialogContext(nil)
        XCTAssertEqual(footer.dialogContextText, "")
        XCTAssertFalse(footer.isContextIconVisible)
    }

    // MARK: - 4. Zero Row Clipping Across 1-Row, 6-Row, and Permission Banner States

    func testZeroRowClippingAcrossOneRowSixRowsAndPermissionBannerStates() {
        let controller = makeController(accessibilityTrusted: false)
        defer { controller.hide() }

        let listView = controller.viewController.resultsListView

        // Case A: 1 row + permission banner visible + inline status toast.
        controller.show(attachedTo: makeDialog(), entries: makeEntries(count: 1), query: "")
        XCTAssertTrue(controller.viewController.isPermissionBannerVisible)
        controller.setStatusMessage("正在跳转至 fos…", isError: false)
        controller.panel.layoutIfNeeded()

        guard let singleRowRect = listView.rectForVisibleEntry(at: 0) else {
            return XCTFail("Expected visible row 0")
        }
        XCTAssertEqual(singleRowRect.minY, FOSTheme.listVerticalPadding, accuracy: 0.5)
        XCTAssertEqual(singleRowRect.height, FOSTheme.rowHeight, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(singleRowRect.minY, listView.bounds.minY - 0.5)
        XCTAssertLessThanOrEqual(singleRowRect.maxY, listView.bounds.maxY + 0.5)

        // Case B: 6 rows + permission banner visible.
        controller.updateEntries(makeEntries(count: 6))
        controller.panel.layoutIfNeeded()

        guard let firstWithBanner = listView.rectForVisibleEntry(at: 0),
              let lastWithBanner = listView.rectForVisibleEntry(at: 5) else {
            return XCTFail("Expected visible rows 0..5")
        }
        XCTAssertGreaterThanOrEqual(firstWithBanner.minY, listView.bounds.minY - 0.5)
        XCTAssertLessThanOrEqual(lastWithBanner.maxY, listView.bounds.maxY + 0.5)

        // Case C: Collapse permission banner while keeping 6 rows — height drops by exact permissionBannerHeight, zero clipping.
        let heightWithBanner = controller.panel.frame.height
        controller.viewController.setPermissionBannerVisible(false)
        controller.panel.layoutIfNeeded()
        XCTAssertEqual(controller.panel.frame.height, heightWithBanner - FOSTheme.permissionBannerHeight, accuracy: 0.5)

        guard let firstNoBanner = listView.rectForVisibleEntry(at: 0),
              let lastNoBanner = listView.rectForVisibleEntry(at: 5) else {
            return XCTFail("Expected visible rows 0..5 without banner")
        }
        XCTAssertGreaterThanOrEqual(firstNoBanner.minY, listView.bounds.minY - 0.5)
        XCTAssertLessThanOrEqual(lastNoBanner.maxY, listView.bounds.maxY + 0.5)

        // Case D: Compact width (460pt) and empty state layout cleanly without constraint ambiguity.
        settings.barWidthMode = .compact
        controller.updateEntries([])
        controller.panel.layoutIfNeeded()
        XCTAssertEqual(controller.panel.frame.width, 460, accuracy: 0.5)
        XCTAssertFalse(controller.viewController.view.hasAmbiguousLayout)
    }

    // MARK: - 5. Quiet Row: Capsule, Source App Icons, Hover-Only Star, Ghost/Flat Shortcut, Selection Preservation

    func testQuietRowSourceIconsHoverStarShortcutRevealAndFavoriteSelectionPreservation() {
        let controller = makeController()
        defer { controller.hide() }

        let entries = makeEntries(count: 4)
        controller.show(attachedTo: makeDialog(), entries: entries, query: "")
        controller.panel.layoutIfNeeded()

        // Move selection to row 1 and verify pooled FolderCellView capsule geometry.
        controller.moveSelectionDown()
        XCTAssertEqual(controller.selectedIndex, 1)
        XCTAssertEqual(controller.viewController.resultsListView.selectedRow, 1)

        for appearanceName in [NSAppearance.Name.aqua, .darkAqua] {
            controller.panel.appearance = NSAppearance(named: appearanceName)
            if let rowView = controller.viewController.resultsListView.visibleRowView(forEntryIndex: 1) {
                rowView.layoutSubtreeIfNeeded()
                rowView.viewDidChangeEffectiveAppearance()
                XCTAssertTrue(rowView.isSelected)
                XCTAssertEqual(rowView.capsuleCornerRadius, FOSTheme.Metrics.rowCornerRadius)
                XCTAssertEqual(rowView.capsuleCornerCurve, .continuous)
                // Soft accent-tinted fill and NO border in both appearances.
                XCTAssertEqual(rowView.capsuleBorderWidth, 0, "\(appearanceName.rawValue)")
                XCTAssertEqual(rowView.capsuleFrame.minX, FOSTheme.Metrics.rowHorizontalInset, accuracy: 0.5)
            } else {
                XCTFail("Expected pooled FolderCellView at row 1")
            }
        }

        // Updating favoritePaths preserves selected row 1.
        controller.updateFavoritePaths(["/Users/test/Documents/设计文档"])
        XCTAssertEqual(controller.selectedIndex, 1)
        XCTAssertEqual(controller.viewController.resultsListView.selectedRow, 1)
        let rowAfterFav = controller.viewController.resultsListView.visibleRowView(forEntryIndex: 1)
        XCTAssertEqual(rowAfterFav?.isSelected, true)

        let cell = FolderCellView(frame: NSRect(x: 0, y: 0, width: 560, height: FOSTheme.rowHeight))
        let icons = cell.sourceIconsView

        // Unfavorited, unselected, unhovered -> star hidden, real app icons for all 3 managers, ghost ⌘1.
        cell.configure(with: entries[0], rowIndex: 0, isFavorite: false, isSelected: false, isHovered: false)
        XCTAssertEqual(cell.favoriteButtonAlpha, 0.0, accuracy: 0.01)
        XCTAssertEqual(cell.favoriteButtonAccessibilityLabel, "添加收藏")
        XCTAssertEqual(icons.kinds, [.finder, .bloom, .qspace])
        XCTAssertFalse(icons.isHidden)
        let step = FOSTheme.Metrics.sourceAppIconSize - FOSTheme.Metrics.sourceAppIconOverlap
        XCTAssertEqual(icons.intrinsicContentSize.width, FOSTheme.Metrics.sourceAppIconSize + 2 * step, accuracy: 0.01)
        XCTAssertFalse(cell.shortcutKeycapView.isHidden)
        XCTAssertEqual(cell.shortcutKeycapView.text, "⌘1")
        XCTAssertEqual(cell.shortcutKeycapView.look, .ghost)
        let restingKeycapSize = cell.shortcutKeycapView.intrinsicContentSize

        // Hover reveals the outline star and fills in the shortcut keycap.
        cell.setRowInteractiveState(isSelected: false, isHovered: true, animated: false)
        XCTAssertEqual(cell.favoriteButtonAlpha, 1.0, accuracy: 0.01)
        XCTAssertEqual(cell.shortcutKeycapView.look, .flat)
        XCTAssertFalse(cell.shortcutKeycapView.isEmphasized)

        // Keyboard selection (no hover): keycap filled + emphasized, star stays hidden (hover-only).
        cell.setRowInteractiveState(isSelected: true, isHovered: false, animated: false)
        XCTAssertEqual(cell.favoriteButtonAlpha, 0.0, accuracy: 0.01)
        XCTAssertEqual(cell.shortcutKeycapView.look, .flat)
        XCTAssertTrue(cell.shortcutKeycapView.isEmphasized)
        XCTAssertEqual(cell.shortcutKeycapView.intrinsicContentSize, restingKeycapSize, "Shortcut reveal must not shift layout")

        // Favorited row 10 -> amber star always visible, keycap hidden, single source icon.
        cell.configure(with: entries[1], rowIndex: 10, isFavorite: true, isSelected: false, isHovered: false)
        XCTAssertEqual(cell.favoriteButtonAlpha, 1.0, accuracy: 0.01)
        XCTAssertEqual(cell.favoriteButtonAccessibilityLabel, "取消收藏")
        XCTAssertEqual(icons.kinds, [.bloom])
        XCTAssertTrue(cell.shortcutKeycapView.isHidden)

        // Favorite-only entry -> no app icon cluster (the star alone says "favorite").
        cell.configure(with: entries[3], rowIndex: 3, isFavorite: true, isSelected: false, isHovered: false)
        XCTAssertTrue(icons.kinds.isEmpty)
        XCTAssertTrue(icons.isHidden)
        XCTAssertEqual(cell.favoriteButtonAlpha, 1.0, accuracy: 0.01)
        XCTAssertTrue(cell.sourceIconsView === icons, "Icon cluster is reused, never re-created")
    }

    // MARK: - 6. Header, Filter Strip, Dialog Context Chip & IME / Edit Shortcut Guards

    func testHeaderControlsFilterStripContextChipAndIMEAndEmbeddedControlGuards() {
        let controller = makeController()
        defer { controller.hide() }

        let saveDialog = makeDialog(kind: .save, appName: "Safari")
        controller.show(attachedTo: saveDialog, entries: makeEntries(count: 4), query: "")

        let header = controller.viewController.headerView
        let filterStrip = controller.viewController.filterStripView

        XCTAssertTrue(header.isClearButtonHidden)
        XCTAssertTrue(header.refreshControl.quietIdleTint)
        XCTAssertTrue(header.preferencesControl.quietIdleTint)
        XCTAssertEqual(FOSTheme.searchHeaderHeight, 52)
        // Dialog context moved out of the filter strip into the footer.
        XCTAssertEqual(controller.viewController.footerView.dialogContextText, "保存 · Safari")

        // Quiet segments: only the selected one is filled; empty sources dim.
        XCTAssertEqual(filterStrip.button(for: .all)?.isSelectedPill, true)
        XCTAssertEqual(filterStrip.button(for: .finder)?.isSelectedPill, false)
        XCTAssertEqual(filterStrip.button(for: .finder)?.isDimmed, false)
        controller.setSourceFilter(.qspace)
        XCTAssertEqual(filterStrip.button(for: .qspace)?.isSelectedPill, true)
        XCTAssertEqual(filterStrip.button(for: .all)?.isSelectedPill, false)
        controller.setSourceFilter(.all)
        controller.updateEntries([
            ScoredFolderEntry(entry: FolderEntry(url: URL(fileURLWithPath: "/Users/test/Solo"), source: .finder), score: 0)
        ])
        XCTAssertEqual(filterStrip.button(for: .bloom)?.isDimmed, true)
        XCTAssertEqual(filterStrip.button(for: .finder)?.isDimmed, false)
        controller.updateEntries(makeEntries(count: 4))

        // Non-empty query reveals clear button & accents search icon.
        controller.updateQuery("fos", notifyDelegate: false)
        XCTAssertFalse(header.isClearButtonHidden)
        XCTAssertTrue(header.isSearchIconAccented)

        // Loading indicator state updates cleanly.
        controller.setLoading(true)
        XCTAssertTrue(header.isLoading)
        controller.setLoading(false)
        XCTAssertFalse(header.isLoading)

        // Embedded NSControl hit-test ancestor guard works for direct buttons and nested subviews.
        let quickList = controller.viewController.resultsListView
        let nestedLabel = NSTextField(labelWithString: "inner")
        let button = FOSHoverPillButton(style: .iconOnly)
        button.addSubview(nestedLabel)
        XCTAssertTrue(quickList.isInsideEmbeddedControl(button))
        XCTAssertTrue(quickList.isInsideEmbeddedControl(nestedLabel))

        let plainView = NSView()
        XCTAssertFalse(quickList.isInsideEmbeddedControl(plainView))

        // IME guard blocks non-Command navigation while marked text is active, but permits Command shortcuts.
        controller.focusSearchField()
        let searchInput = controller.viewController.searchField
        XCTAssertTrue(controller.panel.firstResponder === searchInput)
        searchInput.setMarkedText(
            "wen",
            selectedRange: NSRange(location: 3, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(searchInput.hasMarkedText())

        if let downArrow = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: controller.panel.windowNumber,
            context: nil,
            characters: "",
            charactersIgnoringModifiers: "",
            isARepeat: false,
            keyCode: UInt16(kVK_DownArrow)
        ) {
            XCTAssertFalse(controller.panel.shouldInterceptNavigationKey(downArrow))
        }

        if let cmdOne = NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [.command],
            timestamp: 0,
            windowNumber: controller.panel.windowNumber,
            context: nil,
            characters: "1",
            charactersIgnoringModifiers: "1",
            isARepeat: false,
            keyCode: UInt16(kVK_ANSI_1)
        ) {
            XCTAssertTrue(controller.panel.shouldInterceptNavigationKey(cmdOne))
        }

        // Standard edit shortcuts (⌘A / ⌘Z / ⇧⌘Z) route through performKeyEquivalent cleanly.
        searchInput.unmarkText()
        let totalLength = searchInput.string.utf16.count
        XCTAssertEqual(totalLength, 6) // "fos" + committed "wen"
        searchInput.selectionRange = NSRange(location: 0, length: 0)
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
            XCTAssertEqual(searchInput.selectionRange, NSRange(location: 0, length: totalLength))
        }
    }

    // MARK: - 7. Zero Auto Layout Ambiguity Across All States & Appearances

    func testZeroAmbiguousLayoutAcrossAllStatesWidthsAndAppearances() {
        let controller = makeController(accessibilityTrusted: false)
        defer { controller.hide() }

        let widths: [CGFloat] = [420, 460, 640, 880]
        let appearances: [NSAppearance.Name] = [.aqua, .darkAqua]

        for appearanceName in appearances {
            controller.panel.appearance = NSAppearance(named: appearanceName)
            controller.viewController.view.viewDidChangeEffectiveAppearance()

            for width in widths {
                settings.barWidthMode = .matchDialog
                let dialog = makeDialog(frame: CGRect(x: 200, y: 380, width: width, height: 420))

                // Empty (default no-folders copy) + permission banner + error toast -> zero truncation & zero ambiguity
                controller.show(attachedTo: dialog, entries: [], query: "")
                controller.setStatusMessage("这是一条较长的错误提示用于测试省略截断与零约束冲突", isError: true)
                controller.panel.layoutIfNeeded()
                XCTAssertFalse(controller.viewController.view.hasAmbiguousLayout)
                assertOwnedSubtreeUnambiguous(
                    controller.viewController.emptyStateView,
                    context: "emptyState width=\(width) appearance=\(appearanceName.rawValue)"
                )
                let emptyFrame = controller.viewController.emptyTitleFrame
                let emptyIntrinsicW = controller.viewController.emptyTitleIntrinsicWidth
                XCTAssertGreaterThanOrEqual(
                    emptyFrame.width,
                    emptyIntrinsicW - 1.0,
                    "Empty state title truncated at width \(width): \(emptyFrame.width) < \(emptyIntrinsicW)"
                )
                XCTAssertFalse(controller.viewController.emptyActionButton.isHidden)
                // Row-dependent hints step aside when there is nothing to act on.
                XCTAssertTrue(controller.viewController.footerView.isEnterHintHidden)
                XCTAssertTrue(controller.viewController.footerView.isFavoriteHintHidden)

                // Empty with search query -> zero truncation & zero ambiguity
                controller.updateQuery("missing", notifyDelegate: false)
                controller.panel.layoutIfNeeded()
                XCTAssertGreaterThanOrEqual(
                    controller.viewController.emptyTitleFrame.width,
                    controller.viewController.emptyTitleIntrinsicWidth - 1.0
                )
                assertOwnedSubtreeUnambiguous(
                    controller.viewController.emptyStateView,
                    context: "emptyQuery width=\(width) appearance=\(appearanceName.rawValue)"
                )

                // 1 row + no permission banner + info toast
                controller.viewController.setPermissionBannerVisible(false)
                controller.updateEntries(makeEntries(count: 1))
                controller.setStatusMessage("正在跳转至 fos…", isError: false)
                controller.panel.layoutIfNeeded()
                XCTAssertFalse(controller.viewController.view.hasAmbiguousLayout)
                XCTAssertFalse(controller.viewController.footerView.isEnterHintHidden)

                // 6 rows + permission banner + cleared toast (default keycap hints)
                controller.viewController.setPermissionBannerVisible(true)
                controller.updateEntries(makeEntries(count: 6))
                controller.setStatusMessage(nil, isError: false)
                controller.panel.layoutIfNeeded()
                XCTAssertFalse(controller.viewController.view.hasAmbiguousLayout)

                // Verify owned floating bar subviews & NSStackViews have zero layout ambiguity recursively.
                for ownedRoot in [
                    controller.viewController.headerView,
                    controller.viewController.filterStripView,
                    controller.viewController.footerView
                ] {
                    assertOwnedSubtreeUnambiguous(ownedRoot, context: "width=\(width) appearance=\(appearanceName.rawValue)")
                }

                if let cell = controller.viewController.resultsListView.visibleRowView(forEntryIndex: 0) {
                    cell.layoutSubtreeIfNeeded()
                    assertOwnedSubtreeUnambiguous(cell, context: "FolderCellView width=\(width) appearance=\(appearanceName.rawValue)")
                }
            }
        }
    }

    private func assertOwnedSubtreeUnambiguous(_ view: NSView, context: String) {
        // Skip internal descendants of design-system primitives (verified separately) and private AppKit TextKit internals.
        if view is FOSKeycapView || view is FOSSourceBadgeView || view is FOSStatusChipView || view is FOSCalloutBannerView || view is FOSInlineNoticeView {
            return
        }
        let className = NSStringFromClass(type(of: view))
        if className.hasPrefix("_NS") {
            return
        }
        XCTAssertFalse(
            view.hasAmbiguousLayout,
            "Ambiguous layout on \(className) (\(context))"
        )
        for child in view.subviews {
            assertOwnedSubtreeUnambiguous(child, context: context)
        }
    }

    // MARK: - 8. v3 Surface & Design-System Additions

    func testFloatingSurfaceGlassBackendGlazeEdgeAndQuietComponents() {
        let hostWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        hostWindow.isReleasedWhenClosed = false
        defer { hostWindow.close() }
        guard let contentView = hostWindow.contentView else {
            XCTFail("Expected contentView")
            return
        }

        // Surface: Liquid Glass on macOS 26+, vibrancy fallback otherwise; 16pt continuous corners.
        let surface = FOSFloatingSurfaceView()
        surface.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        contentView.addSubview(surface)
        if #available(macOS 26, *) {
            XCTAssertTrue(surface.usesLiquidGlass)
            XCTAssertTrue(surface.subviews.contains { $0 is NSGlassEffectView })
        } else {
            XCTAssertFalse(surface.usesLiquidGlass)
            XCTAssertTrue(surface.subviews.contains { $0 is NSVisualEffectView })
        }
        XCTAssertFalse(FOSFloatingSurfaceView(preferLiquidGlass: false).usesLiquidGlass)
        XCTAssertEqual(surface.layer?.cornerRadius, 16)
        XCTAssertEqual(surface.layer?.cornerCurve, .continuous)
        XCTAssertEqual(surface.edgeBorderWidth, 0.5)

        // Client content sits above the backdrop while the CALayer hairline edge floats above all content.
        let content = NSView()
        surface.addSubview(content)
        XCTAssertGreaterThan(surface.subviews.firstIndex(of: content) ?? 0, 0)
        XCTAssertTrue(
            surface.layer?.sublayers?.contains(where: { $0.borderWidth > 0 && $0.zPosition > 0 }) ?? false,
            "Hairline edge CALayer must float above client content via positive zPosition"
        )

        // Glaze reads near-white in Light and deep graphite in Dark (never mid-grey) even unblurred.
        func glazeComponents(_ name: NSAppearance.Name) -> (luma: CGFloat, alpha: CGFloat) {
            hostWindow.appearance = NSAppearance(named: name)
            surface.viewDidChangeEffectiveAppearance()
            guard let cg = surface.glazeBackgroundColor,
                  let color = NSColor(cgColor: cg)?.usingColorSpace(.sRGB) else { return (0.5, 0) }
            let luma = 0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent
            return (luma, color.alphaComponent)
        }
        let lightGlaze = glazeComponents(.aqua)
        let lightEdge = surface.edgeBorderColor
        let darkGlaze = glazeComponents(.darkAqua)
        let darkEdge = surface.edgeBorderColor
        XCTAssertGreaterThan(lightGlaze.luma, 0.95)
        XCTAssertLessThan(darkGlaze.luma, 0.15)
        XCTAssertGreaterThanOrEqual(lightGlaze.alpha, 0.75)
        XCTAssertGreaterThanOrEqual(darkGlaze.alpha, 0.75)
        XCTAssertNotEqual(lightEdge, darkEdge)

        // Keycap looks share one footprint (ghost -> flat reveal never shifts layout).
        let keycap = FOSKeycapView(text: "⌘3", size: .mini)
        contentView.addSubview(keycap)
        let tactileSize = keycap.intrinsicContentSize
        keycap.look = .ghost
        XCTAssertEqual(keycap.intrinsicContentSize, tactileSize)
        keycap.look = .flat
        keycap.setText("⌘3", isEmphasized: true)
        XCTAssertEqual(keycap.intrinsicContentSize, tactileSize)
        XCTAssertEqual(keycap.layer?.shadowOpacity, 0)

        // Source icon cluster: zero-width when empty, overlapped when several.
        let stack = FOSSourceIconStackView()
        contentView.addSubview(stack)
        stack.configure(kinds: [])
        XCTAssertEqual(stack.intrinsicContentSize.width, 0)
        stack.configure(kinds: [.finder, .qspace])
        XCTAssertEqual(stack.intrinsicContentSize.width, 16 + 11)
        XCTAssertEqual(stack.accessibilityLabel(), "已在 Finder、QSpace 中打开")
        XCTAssertEqual(FOSTheme.sourceAppIcon(for: .bloom).size, NSSize(width: 16, height: 16))

        // Quiet segment: filled only when selected; dimmed idle segments.
        let segment = FOSHoverPillButton(style: .quietSegment)
        segment.setPillTitle("Finder", badgeCount: 3)
        contentView.addSubview(segment)
        hostWindow.appearance = NSAppearance(named: .aqua)
        segment.viewDidChangeEffectiveAppearance()
        let idleFill = segment.layer?.backgroundColor.flatMap { NSColor(cgColor: $0)?.alphaComponent } ?? 0
        XCTAssertEqual(idleFill, 0, accuracy: 0.001)
        let idleWidth = segment.intrinsicContentSize.width
        XCTAssertEqual(segment.attributedTitle.attribute(.font, at: 0, effectiveRange: nil) as? NSFont, FOSTheme.Typography.quietSegment)
        segment.isSelectedPill = true
        XCTAssertEqual(segment.attributedTitle.attribute(.font, at: 0, effectiveRange: nil) as? NSFont, FOSTheme.Typography.quietSegmentSelected)
        XCTAssertEqual(segment.intrinsicContentSize.width, idleWidth, "Selecting a segment must not shift the strip")
        segment.isSelectedPill = false
        XCTAssertEqual(segment.intrinsicContentSize.width, idleWidth)
        segment.isSelectedPill = true
        let selectedFill = segment.layer?.backgroundColor.flatMap { NSColor(cgColor: $0)?.alphaComponent } ?? 0
        XCTAssertGreaterThan(selectedFill, 0)
        XCTAssertEqual(segment.layer?.borderWidth, 0)
        XCTAssertEqual(segment.accessibilityRole(), .radioButton)

        // Text link: borderless, unfilled at rest.
        let link = FOSHoverPillButton(style: .textLink(.controlAccentColor))
        link.setPillTitle("授权")
        contentView.addSubview(link)
        XCTAssertEqual(link.layer?.borderWidth, 0)
        XCTAssertEqual(link.accessibilityRole(), .button)

        // Inline notice: slim, borderless, optional action.
        let notice = FOSInlineNoticeView(symbolName: "lock.shield.fill", message: "未授予辅助功能权限", actionTitle: "授权")
        contentView.addSubview(notice)
        XCTAssertFalse(notice.isActionHidden)
        XCTAssertEqual(notice.messageText, "未授予辅助功能权限")
        XCTAssertEqual(notice.layer?.borderWidth ?? 0, 0)
        notice.update(message: "已授权", actionTitle: nil)
        XCTAssertTrue(notice.isActionHidden)
    }

    // MARK: - 9. Strict Root-Coordinate Vertical Icon & Text Grid Alignment (v4)

    func testStrictVerticalIconAndTextGridAlignmentInRootCoordinates() {
        settings.barWidthMode = .wide // 640pt fixed width
        let controller = makeController()
        defer { controller.hide() }

        let panelWidth: CGFloat = 640
        let mixedEntries: [ScoredFolderEntry] = [
            // Row 0: Finder + .recent (selected)
            ScoredFolderEntry(
                entry: FolderEntry(
                    url: URL(fileURLWithPath: "/Users/lesir/Documents"),
                    source: .finder,
                    isActive: true,
                    rank: 0,
                    secondarySources: [.recent]
                ),
                score: 0
            ),
            // Row 1: QSpace + .recent (idle unstarred)
            ScoredFolderEntry(
                entry: FolderEntry(
                    url: URL(fileURLWithPath: "/Users/lesir/code/fos"),
                    source: .qspace,
                    isActive: false,
                    rank: 1,
                    secondarySources: [.recent]
                ),
                score: 0
            ),
            // Row 2: QSpace without .recent (hovered unstarred)
            ScoredFolderEntry(
                entry: FolderEntry(
                    url: URL(fileURLWithPath: "/Users/lesir"),
                    source: .qspace,
                    isActive: false,
                    rank: 2
                ),
                score: 0
            ),
            // Row 3: QSpace + .recent + .favorite (starred idle)
            ScoredFolderEntry(
                entry: FolderEntry(
                    url: URL(fileURLWithPath: "/Users/lesir/Downloads"),
                    source: .qspace,
                    isActive: false,
                    rank: 3,
                    secondarySources: [.favorite, .recent]
                ),
                score: 0
            ),
            // Row 4: Dual-manager Finder + QSpace + .recent (grows leftward, primary icon locked on vertical axis)
            ScoredFolderEntry(
                entry: FolderEntry(
                    url: URL(fileURLWithPath: "/Users/lesir/Desktop"),
                    source: .finder,
                    isActive: false,
                    rank: 4,
                    secondarySources: [.qspace, .recent]
                ),
                score: 0
            ),
            // Row 5: Pure .recent (no live file managers, not favorite -> renders single clock icon in same column)
            ScoredFolderEntry(
                entry: FolderEntry(
                    url: URL(fileURLWithPath: "/Users/lesir/Archive"),
                    source: .recent,
                    isActive: false,
                    rank: 5
                ),
                score: 0
            )
        ]

        controller.updateFavoritePaths(["/Users/lesir/Downloads"])
        controller.show(
            attachedTo: makeDialog(frame: CGRect(x: 300, y: 380, width: panelWidth, height: 420), appName: "TextEdit"),
            entries: mixedEntries,
            query: ""
        )
        let vc = controller.viewController
        vc.setHoveredRowForTesting(2)

        controller.panel.layoutIfNeeded()
        vc.view.layoutSubtreeIfNeeded()
        vc.resultsListView.layoutSubtreeIfNeeded()

        let rootView = vc.view
        XCTAssertEqual(rootView.bounds.width, panelWidth, accuracy: 0.5)

        // Helper converting a view's Auto Layout visual alignment rect (accounting for NSTextField's 2pt
        // internal lineFragmentPadding alignmentRectInsets) into rootView coordinates.
        func visualAlignmentRectInRoot(_ view: NSView) -> NSRect {
            guard let superview = view.superview else { return view.frame }
            return superview.convert(view.alignmentRect(forFrame: view.frame), to: rootView)
        }

        // Header coordinates in rootView
        let header = vc.headerView
        let headerMagnifierInRoot = header.convert(header.searchIconFrameInHeader, to: rootView)
        let headerSearchFieldInRoot = visualAlignmentRectInRoot(header.searchField)
        let headerGearInRoot = header.convert(header.preferencesGlyphFrameInHeader, to: rootView)

        // Filter strip first pill ("全部") in rootView
        guard let allFilterPill = vc.filterStripView.button(for: .all) else {
            XCTFail("Expected '全部' filter pill button")
            return
        }
        let allFilterPillInRoot = allFilterPill.convert(allFilterPill.bounds, to: rootView)

        // Footer coordinates in rootView
        let footer = vc.footerView
        XCTAssertTrue(footer.isContextIconVisible, "Expected host app icon visible for TextEdit dialog")
        let footerHostIconInRoot = footer.convert(footer.hostIconFrameInFooter, to: rootView)
        let footerContextLabelInRoot = footer.convert(footer.contextLabelFrameInFooter, to: rootView)
        let footerRightStackInRoot = footer.convert(footer.trailingHintsFrameInFooter, to: rootView)

        // Verify left-edge chrome anchors
        XCTAssertEqual(headerMagnifierInRoot.midX, 28.0, accuracy: 0.5)
        XCTAssertEqual(footerHostIconInRoot.midX, 28.0, accuracy: 0.5)
        XCTAssertEqual(allFilterPillInRoot.minX, 16.0, accuracy: 0.5)
        XCTAssertEqual(headerSearchFieldInRoot.minX, 48.0, accuracy: 0.5)
        XCTAssertEqual(footerContextLabelInRoot.minX, 48.0, accuracy: 0.5)
        XCTAssertEqual(headerGearInRoot.maxX, panelWidth - 16.0, accuracy: 1.0)

        // Verify footer bottom & right breathing room (zero cramping/clipping)
        XCTAssertLessThanOrEqual(footerRightStackInRoot.maxX, panelWidth - 14.0)
        for footerSubviewFrame in [footerHostIconInRoot, footerContextLabelInRoot, footerRightStackInRoot] {
            XCTAssertGreaterThanOrEqual(
                footerSubviewFrame.minY,
                7.0,
                "Footer subview too close to bottom edge: \(footerSubviewFrame)"
            )
        }

        // Verify source filtering & strict vertical axes across all 6 rows
        let expectedKindsByRow: [[FileManagerKind]] = [
            [.finder],
            [.qspace],
            [.qspace],
            [.qspace],
            [.finder, .qspace],
            [.recent]
        ]

        var primaryAppIconMaxXs: [CGFloat] = []
        var keycapLabelCenterXs: [CGFloat] = []
        var keycapMaxXs: [CGFloat] = []

        for row in 0..<mixedEntries.count {
            guard let cell = vc.resultsListView.visibleRowView(forEntryIndex: row) else {
                XCTFail("Missing pooled FolderCellView at row \(row)")
                return
            }
            cell.layoutSubtreeIfNeeded()

            // Source icons must never be polluted by .recent or .favorite on live manager rows
            XCTAssertEqual(cell.sourceIconsView.kinds, expectedKindsByRow[row], "Row \(row) source kinds")

            // Selection/hover capsule symmetric [8, width - 8]
            let capsuleInRoot = cell.convert(cell.capsuleFrame, to: rootView)
            XCTAssertEqual(capsuleInRoot.minX, 8.0, accuracy: 0.5, "Row \(row) capsule minX")
            XCTAssertEqual(capsuleInRoot.maxX, panelWidth - 8.0, accuracy: 0.5, "Row \(row) capsule maxX")

            // Left icon centerX == 28pt (flush left edge == 16pt with '全部' filter pill)
            let rowFolderIconInRoot = cell.convert(cell.folderIconFrame, to: rootView)
            XCTAssertLessThanOrEqual(abs(headerMagnifierInRoot.midX - rowFolderIconInRoot.midX), 1.0, "Row \(row) magnifier vs folder icon")
            XCTAssertLessThanOrEqual(abs(rowFolderIconInRoot.midX - footerHostIconInRoot.midX), 1.0, "Row \(row) folder icon vs footer icon")
            XCTAssertEqual(rowFolderIconInRoot.minX, allFilterPillInRoot.minX, accuracy: 0.5, "Row \(row) folder icon minX vs filter pill")

            // Left text visual glyph leading == 48pt (identical across header, rows, and footer)
            let titleInRoot = cell.convert(cell.titleFrame, to: rootView)
            let pathInRoot = cell.convert(cell.pathFrame, to: rootView)
            XCTAssertEqual(titleInRoot.minX, 48.0, accuracy: 0.5, "Row \(row) title minX")
            XCTAssertEqual(pathInRoot.minX, 48.0, accuracy: 0.5, "Row \(row) path minX")
            XCTAssertEqual(titleInRoot.minX, headerSearchFieldInRoot.minX, accuracy: 0.5, "Row \(row) title vs header search text")
            XCTAssertEqual(titleInRoot.minX, footerContextLabelInRoot.minX, accuracy: 0.5, "Row \(row) title vs footer text")

            // Favorite star slot sits cleanly to the LEFT of source app icons
            let starInRoot = cell.favoriteStarButton.convert(cell.favoriteStarButton.bounds, to: rootView)
            let iconStackInRoot = cell.convert(cell.sourceIconsView.frame, to: rootView)
            XCTAssertLessThanOrEqual(starInRoot.maxX, iconStackInRoot.minX - 7.5, "Row \(row) star must sit >=8pt left of source icons")

            // Primary source app icon maxX in rootView
            let primaryIconInRoot = cell.convert(cell.sourceIconsView.primaryIconRectInRow, to: rootView)
            primaryAppIconMaxXs.append(primaryIconInRoot.maxX)

            // Keycap box maxX & keycap label centerX in rootView (.flat on selected/hovered rows 0 & 2, .ghost on idle rows 1,3,4,5)
            let expectedLook: FOSKeycapView.Look = (row == 0 || row == 2) ? .flat : .ghost
            XCTAssertEqual(cell.shortcutKeycapView.look, expectedLook, "Row \(row) keycap look")
            let keycapInRoot = cell.convert(cell.shortcutKeycapView.frame, to: rootView)
            let keycapLabelInRoot = cell.convert(cell.shortcutKeycapView.labelFrameInRow, to: rootView)
            keycapMaxXs.append(keycapInRoot.maxX)
            keycapLabelCenterXs.append(keycapLabelInRoot.midX)

            XCTAssertLessThanOrEqual(abs(keycapInRoot.maxX - footerRightStackInRoot.maxX), 2.0, "Row \(row) keycap vs footer trailing")
        }

        // Across ALL rows: primary Source App Icon maxX is IDENTICAL within <= 0.5pt!
        if let firstIconMaxX = primaryAppIconMaxXs.first {
            for (row, maxX) in primaryAppIconMaxXs.enumerated() {
                XCTAssertEqual(maxX, firstIconMaxX, accuracy: 0.5, "Row \(row) primary source icon maxX drifted")
            }
        }

        // Across ALL rows (.flat vs .ghost, ⌘1..⌘6): ⌘N label centerX is IDENTICAL within <= 0.5pt!
        if let firstLabelCenterX = keycapLabelCenterXs.first {
            for (row, centerX) in keycapLabelCenterXs.enumerated() {
                XCTAssertEqual(centerX, firstLabelCenterX, accuracy: 0.5, "Row \(row) ⌘N label centerX drifted")
            }
        }

        // Across ALL rows: keycap trailing edge == panelWidth - 16pt
        for (row, maxX) in keycapMaxXs.enumerated() {
            XCTAssertEqual(maxX, panelWidth - 16.0, accuracy: 0.5, "Row \(row) keycap maxX")
        }
    }

    // MARK: - 10. Pooled Virtual Scrolling, Instant 1-Frame Show, Zero SF Symbols & Async Icons

    func testPooledVirtualScrollingBoundsRowAllocationAndSupportsKeyboardAndOffsetScrolling() {
        settings.maxVisibleRows = 6
        let controller = makeController()
        defer { controller.reclaimIdleResources() }

        let entries = makeEntries(count: 25)
        controller.show(attachedTo: makeDialog(), entries: entries, query: "")
        controller.panel.layoutIfNeeded()

        let listView = controller.viewController.resultsListView
        // Pool size is strictly bounded to maxVisibleRows (6), never allocating 25 views!
        XCTAssertEqual(listView.visibleSlotCount, 6)
        XCTAssertEqual(listView.pooledRowViewCount, 6)
        XCTAssertEqual(listView.scrollOffset, 0)
        XCTAssertNotNil(listView.visibleRowView(forEntryIndex: 0))
        XCTAssertNotNil(listView.visibleRowView(forEntryIndex: 5))
        XCTAssertNil(listView.visibleRowView(forEntryIndex: 6))

        // Stepping down with keyboard past slot 5 scrolls virtual window without expanding pool.
        for _ in 0..<8 {
            controller.moveSelectionDown()
        }
        XCTAssertEqual(controller.selectedIndex, 8)
        XCTAssertEqual(listView.selectedRow, 8)
        XCTAssertEqual(listView.scrollOffset, 3)
        XCTAssertEqual(listView.pooledRowViewCount, 6)
        XCTAssertNil(listView.visibleRowView(forEntryIndex: 2))
        XCTAssertEqual(listView.visibleRowView(forEntryIndex: 8)?.isSelected, true)

        // Direct scroll offset clamping and wrap-up to last entry.
        listView.setScrollOffset(999)
        XCTAssertEqual(listView.scrollOffset, 19)
        XCTAssertNotNil(listView.visibleRowView(forEntryIndex: 24))
        XCTAssertNil(listView.visibleRowView(forEntryIndex: 18))

        controller.setSourceFilter(.all)
        controller.moveSelectionUp()
        XCTAssertEqual(controller.selectedIndex, 7)
        XCTAssertEqual(listView.scrollOffset, 7)
        XCTAssertEqual(listView.visibleRowView(forEntryIndex: 7)?.isSelected, true)

        // Tab / Shift+Tab filter cycling works cleanly.
        controller.cycleSourceFilter(forward: true)
        XCTAssertEqual(controller.activeSourceFilter, .finder)
        controller.cycleSourceFilter(forward: false)
        XCTAssertEqual(controller.activeSourceFilter, .all)
    }

    func testInstantOneFrameShowAlphaOneAndLazyFieldEditorWithoutLiquidGlassOrSFSymbols() {
        let controller = makeController()
        defer { controller.reclaimIdleResources() }

        // Even if startup refreshed entries before pre-warm, prewarmOffscreen() must NOT bind
        // entries or trigger FolderIconCache / IconServices before the first real dialog opens.
        FolderIconCache.shared.clear()
        controller.updateEntries(makeEntries(count: 4))
        controller.prewarmOffscreen()
        XCTAssertTrue(controller.isPanelLoaded)
        XCTAssertFalse(controller.isVisible)
        XCTAssertEqual(
            FolderIconCache.shared.cachedCount,
            0,
            "Offscreen pre-warm must not replay entries or trigger IconServices before first show"
        )
        XCTAssertNil(
            controller.panel.fieldEditor(false, for: controller.viewController.searchField),
            "Pre-warming must never eagerly allocate TransparentFieldEditor"
        )

        // Floating bar MUST use vibrancy (NSVisualEffectView), NEVER NSGlassEffectView.
        let vc = controller.viewController
        XCTAssertFalse(vc.surfaceView.usesLiquidGlass)
        XCTAssertTrue(vc.surfaceView.subviews.contains { $0 is NSVisualEffectView })

        // Verify ultra-lean view hierarchy: 0 NSTextField, 0 NSTextView, 0 NSButton, 0 NSImageView.
        func collectViews(in root: NSView) -> [NSView] {
            [root] + root.subviews.flatMap { collectViews(in: $0) }
        }
        let allSubtreeViews = collectViews(in: vc.view)
        XCTAssertEqual(
            allSubtreeViews.filter { $0 is NSTextField }.count,
            0,
            "Floating bar must use pure CALayer/NSTextInputClient views (zero NSTextField)"
        )
        XCTAssertEqual(
            allSubtreeViews.filter { $0 is NSTextView }.count,
            0,
            "Floating bar must never allocate NSTextView / TextKit"
        )
        XCTAssertEqual(
            allSubtreeViews.filter { $0 is NSButton }.count,
            0,
            "Floating bar must use pure CALayer FOSLayerButton instead of NSButton"
        )
        XCTAssertEqual(
            allSubtreeViews.filter { $0 is NSImageView }.count,
            0,
            "Floating bar must use CALayer.contents instead of NSImageView"
        )

        // Show must immediately present at alphaValue == 1.0 (zero 130ms fade-in from 0.01).
        controller.show(attachedTo: makeDialog(), entries: makeEntries(count: 4), query: "")
        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(controller.panel.alphaValue, 1.0, accuracy: 0.001)
        XCTAssertNil(
            controller.panel.fieldEditor(false, for: vc.searchField),
            "Initial non-activating show must keep TransparentFieldEditor lazy until focused"
        )

        // Verify floating bar icons are pure-CoreGraphics rasterized bitmaps (ZERO SF Symbols).
        func assertPureBitmapIcon(_ image: NSImage?, label: String) {
            guard let image else {
                XCTFail("Expected non-nil vector bitmap image for \(label)")
                return
            }
            XCTAssertFalse(image.representations.isEmpty, "\(label) should have a bitmap representation")
            for rep in image.representations {
                let repClass = NSStringFromClass(type(of: rep))
                XCTAssertFalse(
                    repClass.contains("Symbol"),
                    "\(label) must not use SF Symbol representation (got \(repClass))"
                )
            }
        }

        assertPureBitmapIcon(vc.headerView.searchIconNSImage, label: "header magnifier")
        assertPureBitmapIcon(vc.headerView.refreshControl.iconNSImage, label: "header refresh")
        assertPureBitmapIcon(vc.headerView.preferencesControl.iconNSImage, label: "header gear")
        if let row0 = vc.resultsListView.visibleRowView(forEntryIndex: 0) {
            assertPureBitmapIcon(row0.favoriteStarButton.iconNSImage, label: "row favorite star")
        } else {
            XCTFail("Expected row 0")
        }

        // Verify focusing & typing in QuickJumpSearchField works via pure NSTextInputClient
        // without EVER allocating a TextKit field editor, and supports Undo/Redo + idle cleanup.
        controller.focusSearchField()
        XCTAssertTrue(controller.panel.firstResponder === vc.searchField)
        XCTAssertNil(controller.panel.fieldEditor(false, for: vc.searchField))
        vc.searchField.insertText("fos", replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertEqual(vc.searchField.stringValue, "fos")
        vc.searchField.undo()
        XCTAssertEqual(vc.searchField.stringValue, "")
        vc.searchField.redo()
        XCTAssertEqual(vc.searchField.stringValue, "fos")
        controller.hide()
        controller.performIdleMaintenance()
        XCTAssertNil(controller.panel.fieldEditor(false, for: vc.searchField))

        // Re-showing after idle backing purge must repaint rows, search field, and footer cleanly.
        controller.show(attachedTo: makeDialog(), entries: makeEntries(count: 3), query: "")
        controller.panel.layoutIfNeeded()
        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(controller.panel.alphaValue, 1.0, accuracy: 0.001)
        XCTAssertTrue(vc.footerView.isContextIconVisible)
        XCTAssertNotNil(vc.resultsListView.visibleRowView(forEntryIndex: 0))
        XCTAssertFalse(vc.resultsListView.visibleRowView(forEntryIndex: 0)?.renderedTitleAttributedString.string.isEmpty ?? true)

        for glyph in FOSVectorGlyph.allCases {
            let cg = glyph.cgImage(size: 16, tintColor: .labelColor)
            XCTAssertNotNil(cg, "FOSVectorGlyph.\(glyph) must render a valid CGImage")
        }
    }

    func testAsyncFolderAndAppIconResolutionDoesNotBlockAndPopulatesCaches() async {
        let folderCache = FolderIconCache()
        let size = NSSize(width: 24, height: 24)

        // Placeholder is available synchronously with zero cache population or IconServices I/O.
        XCTAssertNotNil(folderCache.placeholderFolderCGImage(size: size))
        XCTAssertNil(folderCache.cachedIconCGImage(forPath: "/tmp", size: size))
        XCTAssertEqual(folderCache.cachedCount, 0)

        let exp = expectation(description: "async folder icon resolves")
        var resolvedCG: CGImage?
        folderCache.resolveIconAsync(forPath: "/tmp", size: size) { cg in
            resolvedCG = cg
            exp.fulfill()
        }
        await fulfillment(of: [exp], timeout: 3.0)

        XCTAssertNotNil(resolvedCG)
        XCTAssertNotNil(folderCache.cachedIconCGImage(forPath: "/tmp", size: size))
        XCTAssertEqual(folderCache.cachedCount, 1)

        // AppIconCache resolves Finder asynchronously without blocking.
        let appCache = AppIconCache()
        XCTAssertNotNil(appCache.placeholderSourceIconCGImage(for: .finder, side: 16))
        XCTAssertNotNil(appCache.placeholderHostIconCGImage(appName: "TextEdit", side: 16))

        let appExp = expectation(description: "async Finder icon resolves")
        var finderCG: CGImage?
        appCache.resolveSourceIconAsync(for: .finder, side: 16) { cg in
            finderCG = cg
            appExp.fulfill()
        }
        await fulfillment(of: [appExp], timeout: 3.0)
        XCTAssertNotNil(finderCG)
        XCTAssertNotNil(appCache.cachedSourceIconCGImage(for: .finder, side: 16))
    }

    func testFirstClickRowHitTestRoutesTitleClicksToRowAndStarClicksToButtonAndArmsSearchField() {
        let controller = makeController()
        defer { controller.reclaimIdleResources() }

        let entries = makeEntries(count: 3)
        controller.updateFavoritePaths([entries[0].entry.path])
        controller.show(attachedTo: makeDialog(), entries: entries, query: "")
        controller.panel.layoutIfNeeded()

        let vc = controller.viewController
        let listView = vc.resultsListView

        // 1. Standalone static label NSTextField is NOT an interactive embedded control, while buttons
        //    (and labels nested inside buttons) ARE embedded controls.
        let standaloneLabel = NSTextField(labelWithString: "Folder Title")
        XCTAssertFalse(listView.isInsideEmbeddedControl(standaloneLabel))

        guard let row0 = listView.visibleRowView(forEntryIndex: 0) else {
            return XCTFail("Expected visible row 0")
        }

        // 2. Clicking on row title/path text hits FolderCellView (acceptsFirstMouse == true) and triggers row click.
        let titleMidInList = row0.convert(
            NSPoint(x: row0.titleFrame.midX, y: row0.titleFrame.midY),
            to: listView
        )
        let titleHit = row0.hitTest(titleMidInList)
        XCTAssertTrue(titleHit === row0, "Clicks on static title/path text must route to FolderCellView for reliable first-click jump")
        XCTAssertEqual(titleHit?.acceptsFirstMouse(for: nil), true)

        // 3. Clicking on visible favorite star hits favoriteButton directly (not FolderCellView).
        let starMidInList = row0.convert(
            NSPoint(x: row0.favoriteStarButton.frame.midX, y: row0.favoriteStarButton.frame.midY),
            to: listView
        )
        let starHit = row0.hitTest(starMidInList)
        XCTAssertTrue(starHit === row0.favoriteStarButton, "Clicks on visible favorite star must hit favoriteButton directly")
        XCTAssertTrue(listView.isInsideEmbeddedControl(row0.favoriteStarButton))

        // 4. First click inside QuickJumpSearchField on a passive non-key FloatingBarPanel arms
        //    allowsAutomaticFirstResponder before AppKit dispatches mouseDown so 1 click focuses search.
        let searchField = vc.searchField
        XCTAssertFalse(searchField.allowsAutomaticFirstResponder, "Passive show must keep automatic first responder disarmed")
        XCTAssertTrue(searchField.needsPanelToBecomeKey, "Search field must declare needsPanelToBecomeKey for single-click focus")

        let searchCenterInWindow = searchField.convert(
            NSPoint(x: searchField.bounds.midX, y: searchField.bounds.midY),
            to: nil
        )
        XCTAssertTrue(
            controller.panel.armSearchFieldForMouseDown(atWindowLocation: searchCenterInWindow),
            "Left-mouse-down over search field must arm allowsAutomaticFirstResponder before AppKit dispatches mouseDown"
        )
        XCTAssertTrue(searchField.allowsAutomaticFirstResponder)
        XCTAssertTrue(searchField.acceptsFirstResponder)

        // Clicking outside the search field (e.g. on row 0) must NOT arm automatic search focus.
        vc.headerView.disarmAutomaticSearchFocus()
        let row0CenterInWindow = row0.convert(
            NSPoint(x: row0.bounds.midX, y: row0.bounds.midY),
            to: nil
        )
        XCTAssertFalse(controller.panel.armSearchFieldForMouseDown(atWindowLocation: row0CenterInWindow))
        XCTAssertFalse(searchField.allowsAutomaticFirstResponder)
    }

    // MARK: - 12. Regression Guards: Prewarm Favorite Sync & Post-Idle CATextLayer Repaint

    func testPrewarmPreservesPreviouslyConfiguredFavoritePathsOnFirstShow() {
        let controller = makeController()
        defer { controller.reclaimIdleResources() }

        let targetPath = "/Users/lesir/code/fos"
        // Simulate AppDelegate.applicationDidFinishLaunching syncing favorites BEFORE prewarmOffscreen().
        controller.updateFavoritePaths([targetPath])
        controller.prewarmOffscreen()
        XCTAssertTrue(controller.isPanelLoaded)
        XCTAssertFalse(controller.isVisible)

        let finderEntry = ScoredFolderEntry(
            entry: FolderEntry(url: URL(fileURLWithPath: targetPath, isDirectory: true), source: .finder, isActive: true),
            score: 100
        )
        controller.show(attachedTo: makeDialog(), entries: [finderEntry], query: "")
        controller.panel.layoutIfNeeded()

        guard let row0 = controller.viewController.resultsListView.visibleRowView(forEntryIndex: 0) else {
            return XCTFail("Expected visible row 0")
        }
        XCTAssertEqual(row0.favoriteButtonAlpha, 1.0, accuracy: 0.01, "Favorited Finder entry must show amber star immediately after prewarm")
        XCTAssertEqual(row0.favoriteButtonAccessibilityLabel, "取消收藏")

        // Filter strip favorite pill must count the live favorited Finder entry (not dimmed).
        XCTAssertEqual(controller.viewController.filterStripView.button(for: .favorite)?.isDimmed, false)
        XCTAssertEqual(controller.viewController.filterStripView.button(for: .favorite)?.badgeCount, 1)
    }

    func testIdleBackingPurgeCleanlyRepaintsPlaceholderEmptyStateAndRowsOnReshow() {
        let controller = makeController()
        defer { controller.reclaimIdleResources() }

        let entries = makeEntries(count: 3)
        controller.show(attachedTo: makeDialog(), entries: entries, query: "")
        CATransaction.flush()

        // Hide and run 10s idle maintenance (detaches NSPanel & clears transient CATextLayer strings/contents).
        controller.hide()
        controller.performIdleMaintenance()
        XCTAssertFalse(controller.isPanelLoaded, "Idle maintenance should detach hidden NSPanel backing")
        XCTAssertTrue(controller.isViewControllerLoaded, "Idle maintenance should keep viewController warm")

        // 1. Re-show with empty entries & empty query: search placeholder AND empty state title must rasterize non-nil contents.
        controller.show(attachedTo: makeDialog(windowNumber: 201), entries: [], query: "")
        controller.panel.layoutIfNeeded()
        CATransaction.flush()

        let vc = controller.viewController
        XCTAssertTrue(controller.isPanelLoaded)
        XCTAssertNotNil(vc.searchField.placeholderLayerForTesting.string, "Search placeholder string must be restored after idle purge")
        XCTAssertNotNil(vc.searchField.placeholderLayerForTesting.contents, "Search placeholder CATextLayer must re-rasterize backing contents")
        XCTAssertNotNil(vc.emptyTitleLayerForTesting.string, "Empty state title string must be restored after idle purge")
        XCTAssertNotNil(vc.emptyTitleLayerForTesting.contents, "Empty state title CATextLayer must re-rasterize backing contents")

        // 2. Re-show with entries & query: search text AND row title/path layers must rasterize non-nil contents.
        controller.show(attachedTo: makeDialog(windowNumber: 202), entries: entries, query: "fos")
        controller.panel.layoutIfNeeded()
        CATransaction.flush()

        XCTAssertNotNil(vc.searchField.textLayerForTesting.string)
        XCTAssertNotNil(vc.searchField.textLayerForTesting.contents, "Search text CATextLayer must rasterize backing contents")
        if let row0 = vc.resultsListView.visibleRowView(forEntryIndex: 0) {
            XCTAssertNotNil(row0.titleLayerForTesting.contents, "Row title CATextLayer must rasterize backing contents")
            XCTAssertNotNil(row0.pathLayerForTesting.contents, "Row path CATextLayer must rasterize backing contents")
        } else {
            XCTFail("Expected visible row 0 after re-show")
        }
    }
}
