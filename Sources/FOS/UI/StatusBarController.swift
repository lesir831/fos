import AppKit
import Darwin
import Foundation

/// Native macOS menu bar controller (`NSStatusItem` + rich `NSMenu`) for FOS.
@MainActor
public final class StatusBarController: NSObject, StatusBarControlling {
    public weak var delegate: (any StatusBarDelegate)?

    /// Optional action overrides used by `--helper-status-menu` to forward menu actions over IPC
    /// instead of executing them directly inside the short-lived menu helper process.
    public var onTestOpenPanel: (@MainActor () -> Void)?
    public var onTestSavePanel: (@MainActor () -> Void)?
    public var onRevealFolder: (@MainActor (String) -> Void)?
    public var onCopyFolderPath: (@MainActor (String) -> Void)?

    public private(set) var statusItem: NSStatusItem?

    /// Lazily populated status bar `NSMenu`. While the menu is closed, items and SF Symbol / folder
    /// icons are NOT materialized so idle memory stays at the bare AppKit floor. Accessing `menu`
    /// or opening it via the menu bar automatically populates the latest items on demand.
    public var menu: NSMenu {
        if isMenuDirty {
            rebuildMenu()
        }
        return backingMenu
    }

    /// `true` when menu items are currently materialized in memory (i.e. menu is open or inspected).
    public var isMenuMaterialized: Bool {
        !backingMenu.items.isEmpty
    }

    public private(set) var isEnabled: Bool
    public private(set) var isAccessibilityTrusted: Bool = false
    public private(set) var activeDialog: OpenSaveDialogInfo?
    public private(set) var providerStatuses: [ProviderStatusSummary] = []
    public private(set) var openFolders: [FolderEntry] = []

    private let backingMenu: NSMenu
    private let wink = IconWink()
    private let settings: FOSSettings
    private let folderProvider: (() async -> [FolderEntry])?
    private let testDialogHelper: TestDialogHelper
    private var folderRefreshTask: Task<Void, Never>?
    private var isMenuOpen: Bool = false
    private var isMenuDirty: Bool = true
    private var providerStatusItemsByKind: [FileManagerKind: NSMenuItem] = [:]
    private var quickFoldersSubmenuItem: NSMenuItem?
    private weak var quickFoldersSubmenu: NSMenu?
    private var quickFoldersSubmenuIconsLoaded: Bool = false
    private var menuCloseGeneration: UInt64 = 0
    private var symbolImageCache: [String: NSImage] = [:]

    public init(
        settings: FOSSettings = .shared,
        folderProvider: (() async -> [FolderEntry])? = nil,
        testDialogHelper: TestDialogHelper = .shared
    ) {
        self.settings = settings
        self.isEnabled = settings.isEnabled
        self.folderProvider = folderProvider
        self.testDialogHelper = testDialogHelper
        self.backingMenu = NSMenu(title: "FOS")
        super.init()

        self.backingMenu.autoenablesItems = false
        self.backingMenu.delegate = self
    }

    // MARK: - StatusBarControlling

    public func setup() {
        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            if let button = item.button {
                button.image = FOSTheme.menuBarIconImage()
                button.imagePosition = .imageOnly
                button.toolTip = "FOS · Fast Open Save"
                button.setAccessibilityLabel("FOS Fast Open Save")
            }
            item.menu = backingMenu
            statusItem = item
        }

        updateStatusButtonAppearance()
        // Defer full NSMenuItem / SF Symbol construction until the user actually clicks the status item.
        isMenuDirty = true
    }

    public func update(
        isEnabled: Bool,
        isAccessibilityTrusted: Bool,
        activeDialog: OpenSaveDialogInfo?,
        providerStatuses: [ProviderStatusSummary]
    ) {
        let structureChanged =
            self.isEnabled != isEnabled ||
            self.isAccessibilityTrusted != isAccessibilityTrusted ||
            self.activeDialog != activeDialog
        let statusesChanged = self.providerStatuses != providerStatuses

        guard structureChanged || statusesChanged else { return }

        self.isEnabled = isEnabled
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.activeDialog = activeDialog
        self.providerStatuses = providerStatuses

        updateStatusButtonAppearance()
        if isMenuOpen {
            if !structureChanged && !providerStatusItemsByKind.isEmpty {
                refreshOpenMenuDynamicItems()
            } else {
                rebuildMenu()
            }
        } else {
            isMenuDirty = true
        }
    }

    /// Updates the cached open folders shown in the quick-access folders submenu.
    public func updateOpenFolders(_ folders: [FolderEntry]) {
        self.openFolders = folders
        if isMenuOpen, let submenu = quickFoldersSubmenuItem?.submenu {
            populateQuickFoldersSubmenu(submenu, loadFolderIcons: quickFoldersSubmenuIconsLoaded)
        } else {
            isMenuDirty = true
        }
    }

    /// Removes the status item from the system menu bar (useful in tests or clean teardown).
    public func teardown() {
        wink.stop()
        folderRefreshTask?.cancel()
        folderRefreshTask = nil
        clearMenuItemsForIdle()
        if let statusItem {
            NSStatusBar.system.removeStatusItem(statusItem)
            self.statusItem = nil
        }
    }

    private func clearMenuItemsForIdle() {
        autoreleasepool {
            quickFoldersSubmenu?.delegate = nil
            quickFoldersSubmenu = nil
            quickFoldersSubmenuIconsLoaded = false
            backingMenu.removeAllItems()
            providerStatusItemsByKind.removeAll(keepingCapacity: false)
            quickFoldersSubmenuItem = nil
            symbolImageCache.removeAll(keepingCapacity: false)
            FolderIconCache.shared.clear()
            AppIconCache.shared.clear()
            FOSTheme.clearStatusDotCache()
            isMenuDirty = true
        }
    }

    // MARK: - Status Item Button Visuals

    private func updateStatusButtonAppearance() {
        guard let button = statusItem?.button else { return }
        button.appearsDisabled = !isEnabled
        let statusSuffix = isEnabled ? "运行中" : "已暂停"
        button.toolTip = "FOS · Fast Open Save (\(statusSuffix))"
    }

    // MARK: - Menu Construction

    /// Monochrome template SF Symbol at menu-glyph size, cached while menu is materialized.
    private func menuSymbol(_ name: String, tint: NSColor? = nil) -> NSImage? {
        let key = "\(name)|\(tint?.description ?? "template")"
        if let cached = symbolImageCache[key] {
            return cached
        }
        guard let image = FOSTheme.symbolImage(name, pointSize: 13, weight: .regular, tintColor: tint) else {
            return nil
        }
        symbolImageCache[key] = image
        return image
    }

    public func rebuildMenu() {
        autoreleasepool {
            rebuildMenuBody()
        }
    }

    private func rebuildMenuBody() {
        isMenuDirty = false
        backingMenu.removeAllItems()
        providerStatusItemsByKind.removeAll()
        quickFoldersSubmenuItem = nil

        // 1. Status header
        backingMenu.addItem(makeHeaderItem())
        if isAccessibilityTrusted {
            backingMenu.addItem(makeTrustedPermissionInfoItem())
        }

        backingMenu.addItem(.separator())

        // 2. Master toggle & (when untrusted) the single permission call-to-action
        let toggleItem = NSMenuItem(
            title: "启用悬浮筛选栏",
            action: #selector(handleToggleEnabled),
            keyEquivalent: ""
        )
        toggleItem.target = self
        toggleItem.state = isEnabled ? .on : .off
        toggleItem.image = menuSymbol("rectangle.and.text.magnifyingglass")
        backingMenu.addItem(toggleItem)

        if !isAccessibilityTrusted {
            let permissionItem = NSMenuItem(
                title: "授权辅助功能权限…",
                action: #selector(handleRequestAccessibilityPermission),
                keyEquivalent: ""
            )
            permissionItem.target = self
            permissionItem.toolTip = "FOS 需要辅助功能权限来识别打开与存储对话框"
            permissionItem.image = menuSymbol("exclamationmark.triangle.fill", tint: .systemOrange)
            backingMenu.addItem(permissionItem)
        }

        backingMenu.addItem(.separator())

        // 3. Live provider statuses
        backingMenu.addItem(NSMenuItem.sectionHeader(title: "文件管理器"))

        let effectiveStatuses = providerStatuses.isEmpty
            ? FileManagerKind.fileManagerApps.map {
                ProviderStatusSummary(
                    kind: $0,
                    isInstalled: isAppInstalled(kind: $0),
                    isRunning: isAppRunning(kind: $0),
                    isEnabled: settings.enabledFileManagers.contains($0),
                    openFolderCount: 0
                )
            }
            : providerStatuses

        for status in effectiveStatuses {
            let statusItem = makeProviderStatusItem(status)
            providerStatusItemsByKind[status.kind] = statusItem
            backingMenu.addItem(statusItem)
        }

        backingMenu.addItem(.separator())

        // 4. Folders
        let foldersSubmenuItem = NSMenuItem(title: "快速访问文件夹", action: nil, keyEquivalent: "")
        foldersSubmenuItem.image = menuSymbol("folder")
        foldersSubmenuItem.submenu = makeQuickFoldersSubmenu()
        quickFoldersSubmenuItem = foldersSubmenuItem
        backingMenu.addItem(foldersSubmenuItem)

        let refreshItem = NSMenuItem(
            title: "刷新打开的文件夹",
            action: #selector(handleRefreshFolders),
            keyEquivalent: "r"
        )
        refreshItem.keyEquivalentModifierMask = [.command]
        refreshItem.target = self
        refreshItem.image = menuSymbol("arrow.clockwise")
        backingMenu.addItem(refreshItem)

        backingMenu.addItem(.separator())

        // 5. Built-in test dialogs
        backingMenu.addItem(NSMenuItem.sectionHeader(title: "测试"))

        let testOpenItem = NSMenuItem(
            title: "打开对话框…",
            action: #selector(handleTestOpenPanel),
            keyEquivalent: ""
        )
        testOpenItem.target = self
        testOpenItem.toolTip = "弹出 NSOpenPanel，测试悬浮筛选栏附着与跳转"
        testOpenItem.image = menuSymbol("doc")
        backingMenu.addItem(testOpenItem)

        let testSaveItem = NSMenuItem(
            title: "存储对话框…",
            action: #selector(handleTestSavePanel),
            keyEquivalent: ""
        )
        testSaveItem.target = self
        testSaveItem.toolTip = "弹出 NSSavePanel（不会写入任何文件）"
        testSaveItem.image = menuSymbol("square.and.arrow.down")
        backingMenu.addItem(testSaveItem)

        backingMenu.addItem(.separator())

        // 6. Settings & Quit
        let prefsItem = NSMenuItem(
            title: "偏好设置…",
            action: #selector(handleOpenPreferences),
            keyEquivalent: ","
        )
        prefsItem.keyEquivalentModifierMask = [.command]
        prefsItem.target = self
        prefsItem.image = menuSymbol("gearshape")
        backingMenu.addItem(prefsItem)

        let quitItem = NSMenuItem(
            title: "退出 FOS",
            action: #selector(handleQuit),
            keyEquivalent: "q"
        )
        quitItem.keyEquivalentModifierMask = [.command]
        quitItem.target = self
        quitItem.image = menuSymbol("power")
        backingMenu.addItem(quitItem)
    }

    private func makeHeaderItem() -> NSMenuItem {
        let item = NSMenuItem()
        item.isEnabled = false
        item.image = FOSTheme.statusDotImage(
            color: isEnabled ? .systemGreen : .tertiaryLabelColor,
            diameter: 8
        )

        let title = NSMutableAttributedString(
            string: "FOS",
            attributes: [
                .font: NSFont.menuFont(ofSize: 13),
                .foregroundColor: NSColor.labelColor
            ]
        )
        title.append(NSAttributedString(
            string: isEnabled ? "  运行中" : "  已暂停",
            attributes: [
                .font: NSFont.menuFont(ofSize: 13),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        ))

        if let dialog = activeDialog {
            let kindName = dialog.dialogKind == .save ? "存储" : "打开"
            let host = dialog.appName ?? dialog.appBundleID ?? "PID \(dialog.pid)"
            title.append(NSAttributedString(
                string: "\n已附着到 \(host) 的\(kindName)对话框",
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11, weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor
                ]
            ))
        }

        item.attributedTitle = title
        return item
    }

    private func makeTrustedPermissionInfoItem() -> NSMenuItem {
        let item = NSMenuItem()
        item.isEnabled = false
        item.image = menuSymbol("checkmark.shield", tint: .secondaryLabelColor)
        item.attributedTitle = NSAttributedString(
            string: "辅助功能权限已授权",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor
            ]
        )
        return item
    }

    private func makeProviderStatusItem(_ status: ProviderStatusSummary) -> NSMenuItem {
        let item = NSMenuItem()
        item.isEnabled = false
        item.image = makeProviderStatusDotImage(status)
        item.attributedTitle = makeProviderStatusAttributedTitle(status)
        return item
    }

    private func makeProviderStatusDotImage(_ status: ProviderStatusSummary) -> NSImage {
        let dotColor: NSColor
        if status.isEnabled && status.isInstalled && status.isRunning {
            dotColor = .systemGreen
        } else {
            dotColor = .tertiaryLabelColor
        }
        return FOSTheme.statusDotImage(color: dotColor, diameter: 7)
    }

    private func makeProviderStatusAttributedTitle(_ status: ProviderStatusSummary) -> NSAttributedString {
        let detailText: String
        if !status.isEnabled {
            detailText = "已停用"
        } else if !status.isInstalled {
            detailText = "未安装"
        } else if status.isRunning {
            detailText = status.openFolderCount > 0
                ? "\(status.openFolderCount) 个文件夹"
                : "运行中"
        } else {
            detailText = "未运行"
        }

        // A tab stop aligns every detail into a crisp second column.
        let paragraph = NSMutableParagraphStyle()
        paragraph.tabStops = [NSTextTab(textAlignment: .left, location: 72)]

        let attr = NSMutableAttributedString(
            string: status.kind.displayName,
            attributes: [
                .font: NSFont.menuFont(ofSize: 13),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph
            ]
        )
        attr.append(NSAttributedString(
            string: "\t\(detailText)",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph
            ]
        ))
        return attr
    }

    private func makeQuickFoldersSubmenu() -> NSMenu {
        let submenu = NSMenu(title: "快速访问文件夹")
        submenu.autoenablesItems = false
        submenu.delegate = self
        quickFoldersSubmenu = submenu
        quickFoldersSubmenuIconsLoaded = false
        populateQuickFoldersSubmenu(submenu, loadFolderIcons: false)
        return submenu
    }

    private func populateQuickFoldersSubmenu(_ submenu: NSMenu, loadFolderIcons: Bool = false) {
        submenu.removeAllItems()
        quickFoldersSubmenuIconsLoaded = loadFolderIcons

        var entries: [FolderEntry] = openFolders
        var seen = Set(entries.map(\.path))

        for favPath in settings.favoritePaths where seen.insert(favPath).inserted {
            entries.append(FolderEntry(url: URL(fileURLWithPath: favPath, isDirectory: true), source: .favorite))
        }
        for recentPath in settings.recentPaths where seen.insert(recentPath).inserted {
            entries.append(FolderEntry(url: URL(fileURLWithPath: recentPath, isDirectory: true), source: .recent))
        }

        if entries.isEmpty {
            let empty = NSMenuItem(title: "没有可显示的文件夹", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
            return
        }

        let iconSize = NSSize(width: 16, height: 16)
        for entry in entries.prefix(16) {
            let sourceTag: String
            switch entry.source {
            case .favorite: sourceTag = "收藏"
            case .recent: sourceTag = "最近"
            default: sourceTag = entry.source.displayName
            }

            let primaryItem = NSMenuItem(
                title: loadFolderIcons ? entry.displayName : "\(entry.displayName)  \(sourceTag)",
                action: #selector(handleRevealFolder(_:)),
                keyEquivalent: ""
            )
            if loadFolderIcons {
                let formatted = NSMutableAttributedString(
                    string: entry.displayName,
                    attributes: [
                        .font: NSFont.menuFont(ofSize: 13),
                        .foregroundColor: NSColor.labelColor
                    ]
                )
                formatted.append(NSAttributedString(
                    string: "  \(sourceTag)",
                    attributes: [
                        .font: NSFont.systemFont(ofSize: 11, weight: .regular),
                        .foregroundColor: NSColor.tertiaryLabelColor
                    ]
                ))
                primaryItem.attributedTitle = formatted
                primaryItem.image = FolderIconCache.shared.icon(forPath: entry.path, size: iconSize)
            }
            primaryItem.target = self
            primaryItem.representedObject = entry.path
            primaryItem.toolTip = "\(entry.abbreviatedPath)\n按住 ⌥ 可复制路径"
            submenu.addItem(primaryItem)

            // Option-key alternate item copies the folder POSIX path directly to clipboard.
            let copyAltItem = NSMenuItem(
                title: "拷贝路径：\(entry.abbreviatedPath)",
                action: #selector(handleCopyFolderPath(_:)),
                keyEquivalent: ""
            )
            copyAltItem.keyEquivalentModifierMask = [.option]
            copyAltItem.isAlternate = true
            copyAltItem.target = self
            copyAltItem.representedObject = entry.path
            if loadFolderIcons {
                copyAltItem.image = menuSymbol("doc.on.doc")
            }
            submenu.addItem(copyAltItem)
        }

        submenu.addItem(.separator())
        let hint = NSMenuItem(title: "按住 ⌥ 可拷贝路径", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        hint.attributedTitle = NSAttributedString(
            string: "按住 ⌥ 可拷贝路径",
            attributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .regular),
                .foregroundColor: NSColor.tertiaryLabelColor
            ]
        )
        submenu.addItem(hint)
    }

    private func syncProviderStatuses(with folders: [FolderEntry]) {
        let countsByKind = Dictionary(grouping: folders, by: \.source).mapValues(\.count)

        if providerStatuses.isEmpty {
            providerStatuses = FileManagerKind.fileManagerApps.map { kind in
                ProviderStatusSummary(
                    kind: kind,
                    isInstalled: isAppInstalled(kind: kind),
                    isRunning: isAppRunning(kind: kind),
                    isEnabled: settings.enabledFileManagers.contains(kind),
                    openFolderCount: countsByKind[kind] ?? 0
                )
            }
        } else {
            providerStatuses = providerStatuses.map { status in
                ProviderStatusSummary(
                    kind: status.kind,
                    isInstalled: status.isInstalled,
                    isRunning: status.isRunning,
                    isEnabled: status.isEnabled,
                    openFolderCount: countsByKind[status.kind] ?? 0
                )
            }
        }
    }

    private func refreshOpenMenuDynamicItems() {
        autoreleasepool {
            for status in providerStatuses {
                guard let item = providerStatusItemsByKind[status.kind] else { continue }
                item.image = makeProviderStatusDotImage(status)
                item.attributedTitle = makeProviderStatusAttributedTitle(status)
            }
            if let submenu = quickFoldersSubmenuItem?.submenu {
                populateQuickFoldersSubmenu(submenu, loadFolderIcons: quickFoldersSubmenuIconsLoaded)
            }
        }
    }

    private func isAppInstalled(kind: FileManagerKind) -> Bool {
        kind.bundleIdentifiers.contains {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil
        }
    }

    private func isAppRunning(kind: FileManagerKind) -> Bool {
        kind.bundleIdentifiers.contains {
            !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty
        }
    }

    // MARK: - Actions

    @objc private func handleToggleEnabled() {
        delegate?.statusBarDidToggleEnabled(self)
    }

    @objc private func handleRequestAccessibilityPermission() {
        delegate?.statusBarDidRequestAccessibilityPermission(self)
    }

    @objc private func handleRefreshFolders() {
        delegate?.statusBarDidRequestRefreshFolders(self)
    }

    @objc private func handleTestOpenPanel() {
        if let onTestOpenPanel {
            onTestOpenPanel()
        } else {
            testDialogHelper.presentTestOpenPanel()
        }
    }

    @objc private func handleTestSavePanel() {
        if let onTestSavePanel {
            onTestSavePanel()
        } else {
            testDialogHelper.presentTestSavePanel()
        }
    }

    @objc private func handleOpenPreferences() {
        delegate?.statusBarDidRequestOpenPreferences(self)
    }

    @objc private func handleQuit() {
        delegate?.statusBarDidRequestQuit(self)
    }

    @objc private func handleRevealFolder(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        if let onRevealFolder {
            onRevealFolder(path)
        } else {
            NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
        }
    }

    @objc private func handleCopyFolderPath(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        if let onCopyFolderPath {
            onCopyFolderPath(path)
        } else {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(path, forType: .string)
            FOSLogger.ui.info("Copied folder path to clipboard: \(path)")
        }
    }
}

// MARK: - NSMenuDelegate

extension StatusBarController: NSMenuDelegate {
    public func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === quickFoldersSubmenu {
            if !quickFoldersSubmenuIconsLoaded {
                populateQuickFoldersSubmenu(menu, loadFolderIcons: true)
            }
            return
        }
        guard menu === backingMenu else { return }
        if isMenuDirty || backingMenu.items.isEmpty {
            rebuildMenu()
        }
    }

    public func menuWillOpen(_ menu: NSMenu) {
        if menu === quickFoldersSubmenu {
            if !quickFoldersSubmenuIconsLoaded {
                populateQuickFoldersSubmenu(menu, loadFolderIcons: true)
            }
            return
        }
        guard menu === backingMenu else { return }
        wink.play(on: statusItem?.button)
        menuCloseGeneration &+= 1
        isMenuOpen = true
        if isMenuDirty || backingMenu.items.isEmpty {
            rebuildMenu()
        }

        guard let folderProvider else { return }
        folderRefreshTask?.cancel()
        folderRefreshTask = Task { [weak self] in
            let fetched = await folderProvider()
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                self.openFolders = fetched
                self.syncProviderStatuses(with: fetched)
                if self.isMenuOpen {
                    self.refreshOpenMenuDynamicItems()
                } else {
                    self.isMenuDirty = true
                }
            }
        }
    }

    public func menuDidClose(_ menu: NSMenu) {
        guard menu === backingMenu else { return }
        isMenuOpen = false
        menuCloseGeneration &+= 1
        let closeGen = menuCloseGeneration
        folderRefreshTask?.cancel()
        folderRefreshTask = nil
        // Release menu item views/icons while idle so closed status menu holds zero raster/SVG memory.
        clearMenuItemsForIdle()
        // Drain after AppKit finishes closing the menu window & Liquid Glass transaction to maximize page reclaim.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard self?.menuCloseGeneration == closeGen else { return }
            malloc_zone_pressure_relief(nil, 0)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard self?.menuCloseGeneration == closeGen else { return }
            malloc_zone_pressure_relief(nil, 0)
        }
    }
}
