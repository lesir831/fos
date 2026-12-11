import CoreGraphics
import Foundation

// MARK: - Helper Process CLI Modes

/// Subprocess execution modes supported by the single `FOS` executable binary.
///
/// Running heavyweight AppKit UI surfaces (`NSOpenPanel`/`NSSavePanel`, Preferences `NSToolbar`,
/// and the Liquid Glass floating bar) in ephemeral child processes spawned from
/// `Bundle.main.executableURL` ensures 100% of their CoreUI / ViewBridge / FinderKit / Metal /
/// SwiftUI / `openAndSavePanelService` memory is reclaimed immediately by macOS when they exit,
/// keeping the resident `FOS` daemon around ~12–20 MB permanently.
public enum FOSHelperMode: String, CaseIterable, Sendable {
    case openDialog = "--helper-open-dialog"
    case saveDialog = "--helper-save-dialog"
    case pickFolder = "--helper-pick-folder"
    case preferences = "--helper-preferences"
    case floatingBar = "--helper-floating-bar"
    case statusMenu = "--helper-status-menu"

    /// Parses the first matching helper mode flag from `arguments` (skipping `argv[0]`).
    public static func parse(arguments: [String]) -> FOSHelperMode? {
        for arg in arguments.dropFirst() {
            if let mode = FOSHelperMode(rawValue: arg) {
                return mode
            }
        }
        return nil
    }
}

/// Resolves the `FOS` binary URL for spawning helper subprocesses.
public enum FOSHelperExecutable {
    /// Returns the `FOS` executable URL when running as the real app/CLI binary, or `nil` when
    /// hosted inside `xctest` / `swiftpm-testing-helper`.
    public static func resolveExecutableURL() -> URL? {
        let candidates: [URL?] = [
            Bundle.main.executableURL,
            CommandLine.arguments.first.map { URL(fileURLWithPath: $0).standardizedFileURL }
        ]

        let fm = FileManager.default
        for candidate in candidates.compactMap({ $0 }) {
            let name = candidate.lastPathComponent.lowercased()
            if name.contains("xctest") || name.contains("testing-helper") || name.hasPrefix("swiftpm") {
                continue
            }
            if fm.isExecutableFile(atPath: candidate.path(percentEncoded: false)) {
                return candidate
            }
        }
        return nil
    }
}

// MARK: - Wire Geometry & Range DTOs

public struct IPCRect: Codable, Equatable, Hashable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(_ rect: CGRect) {
        self.x = Double(rect.origin.x)
        self.y = Double(rect.origin.y)
        self.width = Double(rect.size.width)
        self.height = Double(rect.size.height)
    }

    public var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

/// UTF-16 offset pair encoding a `Range<String.Index>` losslessly across process boundaries
/// (safe for ASCII, CJK, combining marks, and emoji).
public struct IPCRangeOffset: Codable, Equatable, Hashable, Sendable {
    public let location: Int
    public let length: Int

    public init(location: Int, length: Int) {
        self.location = location
        self.length = length
    }

    public static func encode(_ ranges: [Range<String.Index>], in text: String) -> [IPCRangeOffset] {
        ranges.compactMap { range in
            guard range.lowerBound >= text.startIndex,
                  range.upperBound <= text.endIndex,
                  range.lowerBound < range.upperBound else {
                return nil
            }
            let ns = NSRange(range, in: text)
            guard ns.location != NSNotFound, ns.length > 0 else { return nil }
            return IPCRangeOffset(location: ns.location, length: ns.length)
        }
    }

    public static func decode(_ offsets: [IPCRangeOffset], in text: String) -> [Range<String.Index>] {
        let utf16Len = text.utf16.count
        return offsets.compactMap { item in
            guard item.location >= 0,
                  item.length > 0,
                  item.location + item.length <= utf16Len else {
                return nil
            }
            return Range(NSRange(location: item.location, length: item.length), in: text)
        }
    }
}

// MARK: - Domain Model Wire DTOs

public struct IPCDialogInfo: Codable, Equatable, Hashable, Sendable {
    public let pid: Int32
    public let hostAppPID: Int32?
    public let appBundleID: String?
    public let appName: String?
    public let dialogKind: DialogKind
    public let frame: IPCRect
    public let windowNumber: UInt32?
    public let title: String?
    public let isSheet: Bool
    public let isPowerboxPanel: Bool

    public init(_ info: OpenSaveDialogInfo) {
        self.pid = info.pid
        self.hostAppPID = info.hostAppPID
        self.appBundleID = info.appBundleID
        self.appName = info.appName
        self.dialogKind = info.dialogKind
        self.frame = IPCRect(info.frame)
        self.windowNumber = info.windowNumber
        self.title = info.title
        self.isSheet = info.isSheet
        self.isPowerboxPanel = info.isPowerboxPanel
    }

    public func toDomain() -> OpenSaveDialogInfo {
        OpenSaveDialogInfo(
            pid: pid,
            hostAppPID: hostAppPID,
            appBundleID: appBundleID,
            appName: appName,
            dialogKind: dialogKind,
            frame: frame.cgRect,
            windowNumber: windowNumber,
            title: title,
            isSheet: isSheet,
            isPowerboxPanel: isPowerboxPanel
        )
    }
}

public struct IPCFolderEntry: Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let path: String
    public let displayName: String
    public let source: FileManagerKind
    public let sourceBundleID: String?
    public let windowTitle: String?
    public let isActive: Bool
    public let rank: Int
    public let secondarySources: [FileManagerKind]

    public init(_ entry: FolderEntry) {
        self.id = entry.id
        self.path = entry.path
        self.displayName = entry.displayName
        self.source = entry.source
        self.sourceBundleID = entry.sourceBundleID
        self.windowTitle = entry.windowTitle
        self.isActive = entry.isActive
        self.rank = entry.rank
        self.secondarySources = entry.secondarySources
    }

    public func toDomain() -> FolderEntry {
        FolderEntry(
            id: id,
            url: URL(fileURLWithPath: path, isDirectory: true),
            displayName: displayName,
            source: source,
            sourceBundleID: sourceBundleID,
            windowTitle: windowTitle,
            isActive: isActive,
            rank: rank,
            secondarySources: secondarySources,
            timestamp: nil
        )
    }
}

public struct IPCScoredFolderEntry: Codable, Equatable, Hashable, Sendable {
    public let entry: IPCFolderEntry
    public let score: Int
    public let displayNameRanges: [IPCRangeOffset]
    public let pathRanges: [IPCRangeOffset]
    public let abbreviatedPathRanges: [IPCRangeOffset]

    public init(_ scored: ScoredFolderEntry) {
        self.entry = IPCFolderEntry(scored.entry)
        self.score = scored.score
        self.displayNameRanges = IPCRangeOffset.encode(scored.displayNameMatchedRanges, in: scored.entry.displayName)
        self.pathRanges = IPCRangeOffset.encode(scored.pathMatchedRanges, in: scored.entry.path)
        self.abbreviatedPathRanges = IPCRangeOffset.encode(scored.abbreviatedPathMatchedRanges, in: scored.entry.abbreviatedPath)
    }

    public func toDomain() -> ScoredFolderEntry {
        let domainEntry = entry.toDomain()
        return ScoredFolderEntry(
            entry: domainEntry,
            score: score,
            displayNameMatchedRanges: IPCRangeOffset.decode(displayNameRanges, in: domainEntry.displayName),
            pathMatchedRanges: IPCRangeOffset.decode(pathRanges, in: domainEntry.path),
            abbreviatedPathMatchedRanges: IPCRangeOffset.decode(abbreviatedPathRanges, in: domainEntry.abbreviatedPath)
        )
    }
}

public struct IPCProviderStatus: Codable, Equatable, Hashable, Sendable {
    public let kind: FileManagerKind
    public let isInstalled: Bool
    public let isRunning: Bool
    public let isEnabled: Bool
    public let openFolderCount: Int

    public init(_ summary: ProviderStatusSummary) {
        self.kind = summary.kind
        self.isInstalled = summary.isInstalled
        self.isRunning = summary.isRunning
        self.isEnabled = summary.isEnabled
        self.openFolderCount = summary.openFolderCount
    }

    public func toDomain() -> ProviderStatusSummary {
        ProviderStatusSummary(
            kind: kind,
            isInstalled: isInstalled,
            isRunning: isRunning,
            isEnabled: isEnabled,
            openFolderCount: openFolderCount
        )
    }
}

public struct FloatingBarLayoutSnapshot: Codable, Equatable, Hashable, Sendable {
    public let barWidthMode: BarWidthMode
    public let barVerticalOffset: Double
    public let maxVisibleRows: Int

    public init(barWidthMode: BarWidthMode, barVerticalOffset: Double, maxVisibleRows: Int) {
        self.barWidthMode = barWidthMode
        self.barVerticalOffset = barVerticalOffset
        self.maxVisibleRows = maxVisibleRows
    }

    public init(settings: FOSSettings) {
        self.barWidthMode = settings.barWidthMode
        self.barVerticalOffset = Double(settings.barVerticalOffset)
        self.maxVisibleRows = settings.maxVisibleRows
    }
}

// MARK: - Floating Bar Helper IPC Messages

/// Commands sent from the main `FOS` daemon to `FOS --helper-floating-bar` over stdin.
public enum FloatingBarHostCommand: Codable, Equatable, Sendable {
    case show(
        dialog: IPCDialogInfo,
        entries: [IPCScoredFolderEntry],
        query: String,
        favoritePaths: [String],
        isLoading: Bool,
        statusMessage: String?,
        statusIsError: Bool,
        isAccessibilityTrusted: Bool,
        layout: FloatingBarLayoutSnapshot
    )
    case updatePosition(dialog: IPCDialogInfo, layout: FloatingBarLayoutSnapshot)
    case updateEntries(entries: [IPCScoredFolderEntry])
    case updateFavoritePaths(favoritePaths: [String])
    case setLoading(isLoading: Bool)
    case setStatusMessage(message: String?, isError: Bool)
    case focusSearchField
    case relinquishKeyFocus(yieldingToHostPID: Int32?)
    case hide
    case terminate
}

/// Events emitted by `FOS --helper-floating-bar` back to the main `FOS` daemon over stdout.
public enum FloatingBarHelperEvent: Codable, Equatable, Sendable {
    case ready
    case keyFocusChanged(isKey: Bool)
    case didChangeQuery(query: String)
    case didSelectEntry(entry: IPCFolderEntry)
    case didRequestDismiss
    case didRequestRefresh
    case didToggleFavorite(path: String)
    case didRequestPreferences
}

// MARK: - Preferences Helper IPC Messages

/// Commands sent from the main `FOS` daemon to `FOS --helper-preferences` over stdin.
public enum PreferencesHostCommand: Codable, Equatable, Sendable {
    case show(isAccessibilityTrusted: Bool, providerStatuses: [IPCProviderStatus])
    case updateAccessibilityStatus(isTrusted: Bool)
    case updateProviderStatuses(statuses: [IPCProviderStatus])
    case close
}

/// Events emitted by `FOS --helper-preferences` back to the main `FOS` daemon over stdout.
public enum PreferencesHelperEvent: Codable, Equatable, Sendable {
    case ready
    case settingsDidChange(rawKey: String?)
    case windowDidClose
}

// MARK: - Folder Picker & Test Dialog Helper IPC Messages

/// Result payload emitted by `FOS --helper-pick-folder` before exiting.
public struct FolderPickerHelperResult: Codable, Equatable, Sendable {
    public let selectedPaths: [String]

    public init(selectedPaths: [String]) {
        self.selectedPaths = selectedPaths
    }
}

/// State & completion events emitted by `FOS --helper-open-dialog` and `FOS --helper-save-dialog`.
public enum TestDialogHelperEvent: Codable, Equatable, Sendable {
    case panelStateChanged(dialog: IPCDialogInfo?)
    case completed(selectedPath: String?)
}

// MARK: - Status Menu Helper IPC Messages

/// Snapshot sent from the main `FOS` daemon to `FOS --helper-status-menu` over stdin so the
/// ephemeral helper pops up the full native `NSMenu` (Liquid Glass, SF Symbols, status dots,
/// Quick Access Folders submenu) and exits immediately on dismissal.
public struct StatusMenuHostPayload: Codable, Equatable, Sendable {
    public let anchorX: Double
    public let anchorY: Double
    public let isEnabled: Bool
    public let isAccessibilityTrusted: Bool
    public let activeDialog: IPCDialogInfo?
    public let providerStatuses: [IPCProviderStatus]
    public let openFolders: [IPCFolderEntry]
    public let favoritePaths: [String]
    public let recentPaths: [String]

    public init(
        anchorX: Double,
        anchorY: Double,
        isEnabled: Bool,
        isAccessibilityTrusted: Bool,
        activeDialog: IPCDialogInfo?,
        providerStatuses: [IPCProviderStatus],
        openFolders: [IPCFolderEntry],
        favoritePaths: [String],
        recentPaths: [String]
    ) {
        self.anchorX = anchorX
        self.anchorY = anchorY
        self.isEnabled = isEnabled
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.activeDialog = activeDialog
        self.providerStatuses = providerStatuses
        self.openFolders = openFolders
        self.favoritePaths = favoritePaths
        self.recentPaths = recentPaths
    }
}

/// Action emitted by `FOS --helper-status-menu` back to the main `FOS` daemon over stdout before exiting.
public enum StatusMenuHelperAction: Codable, Equatable, Sendable {
    case toggleEnabled
    case requestAccessibilityPermission
    case refreshFolders
    case testOpenPanel
    case testSavePanel
    case openPreferences
    case quit
    case revealFolder(path: String)
    case copyFolderPath(path: String)
    case dismissed
}

// MARK: - Newline-Delimited JSON Framing

public enum FOSJSONLineCodec {
    private static let newlineByte: UInt8 = 0x0A

    public static func encodeLine<T: Encodable>(_ value: T) -> Data? {
        let encoder = JSONEncoder()
        guard var data = try? encoder.encode(value) else { return nil }
        data.append(newlineByte)
        return data
    }

    public static func decodeLine<T: Decodable>(_ type: T.Type, from lineData: Data) -> T? {
        guard !lineData.isEmpty else { return nil }
        let decoder = JSONDecoder()
        return try? decoder.decode(type, from: lineData)
    }
}

/// Stateful incremental newline-delimited frame extractor safe against arbitrary pipe chunk boundaries.
public final class JSONLineBuffer: @unchecked Sendable {
    private var buffer = Data()
    private let lock = NSLock()
    private static let newline: UInt8 = 0x0A
    private static let carriageReturn: UInt8 = 0x0D

    public init() {}

    /// Appends raw bytes read from a pipe and returns all complete lines (excluding trailing CR/LF).
    public func append(_ chunk: Data) -> [Data] {
        guard !chunk.isEmpty else { return [] }
        return lock.withLock {
            buffer.append(chunk)
            var lines: [Data] = []
            while let newlineIdx = buffer.firstIndex(of: Self.newline) {
                var line = buffer[buffer.startIndex..<newlineIdx]
                if line.last == Self.carriageReturn {
                    line = line.dropLast()
                }
                if !line.isEmpty {
                    lines.append(Data(line))
                }
                let nextStart = buffer.index(after: newlineIdx)
                buffer.removeSubrange(buffer.startIndex..<nextStart)
            }
            return lines
        }
    }

    /// Flushes any remaining trailing bytes on EOF.
    public func flushRemainder() -> Data? {
        lock.withLock {
            guard !buffer.isEmpty else { return nil }
            var line = buffer
            while line.last == Self.carriageReturn || line.last == Self.newline {
                line = line.dropLast()
            }
            buffer.removeAll(keepingCapacity: false)
            return line.isEmpty ? nil : Data(line)
        }
    }
}

/// Low-level reliable POSIX `write` helper that writes an entire JSON line atomically without
/// throwing Objective-C `NSFileHandle` exceptions when the peer closes early.
public enum POSIXPipeWriter {
    @discardableResult
    public static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        guard fd >= 0, !data.isEmpty else { return false }
        return data.withUnsafeBytes { rawBuffer -> Bool in
            guard let base = rawBuffer.baseAddress else { return false }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let written = Darwin.write(fd, base.advanced(by: totalWritten), rawBuffer.count - totalWritten)
                if written > 0 {
                    totalWritten += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }
}
