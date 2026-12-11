import Foundation

/// Reads currently open Finder windows (`com.apple.finder`) in front-to-back order.
///
/// Strategy:
/// 1. Guard with `ApplicationQuerying` so closed apps are never auto-launched.
/// 2. Primary: AppleScript querying `every Finder window`, using verified raw AE class codes
///    (`«class cdsk»`, `«class ctrs»`, `«class ccmp»`) so hyphenated SDEF names never compile
///    as subtraction expressions, safely mapping Desktop to `~/Desktop` and skipping Trash,
///    Computer, Recents/smart folders (`.cannedSearch`/`.savedSearch`), AirDrop, and disconnected
///    volumes without aborting remaining windows.
/// 3. Fallback: `AXUIElement` inspection (`AXWindow` + `AXStandardWindow` -> `AXDocument` /
///    `AXURL` / `AXProxy` / toolbar / path-bar leaf) whenever Automation TCC (`-1743`/`-1744`)
///    or AppleScript fails, or as a safety net if AppleScript returns empty output while Finder is running.
public struct FinderProvider: DetailedFileManagerProvider {
    public static let bundleIdentifier = "com.apple.finder"

    public let kind: FileManagerKind = .finder

    private let executor: any AppleScriptExecuting
    private let appQuery: any ApplicationQuerying
    private let axReader: any AXFolderReading
    private let fileSystem: any FileSystemChecking
    private let timeout: TimeInterval
    private let directAEClient: (any DirectAppleEventQuerying)?

    public init(
        executor: any AppleScriptExecuting = AppleScriptExecutor.shared,
        appQuery: any ApplicationQuerying = SystemApplicationQuery.shared,
        axReader: any AXFolderReading = SystemAXFolderReader.shared,
        fileSystem: any FileSystemChecking = SystemFileSystemChecker.shared,
        timeout: TimeInterval = AppleScriptExecutor.defaultTimeout,
        directAEClient: (any DirectAppleEventQuerying)? = nil
    ) {
        self.executor = executor
        self.appQuery = appQuery
        self.axReader = axReader
        self.fileSystem = fileSystem
        self.timeout = timeout
        if let directAEClient {
            self.directAEClient = directAEClient
        } else if (executor as AnyObject) === AppleScriptExecutor.shared {
            self.directAEClient = DirectAppleEventClient.shared
        } else {
            self.directAEClient = nil
        }
    }

    public var isInstalled: Bool {
        appQuery.isInstalled(bundleIdentifier: Self.bundleIdentifier)
    }

    public var isRunning: Bool {
        appQuery.isRunning(bundleIdentifier: Self.bundleIdentifier)
    }

    public func fetchOpenFolders() async -> [FolderEntry] {
        await fetchOpenFoldersDetailed().entries
    }

    public func fetchOpenFoldersDetailed() async -> ProviderFetchOutcome {
        let runningInstances = appQuery.runningInstances(bundleIdentifier: Self.bundleIdentifier)
        guard !runningInstances.isEmpty else {
            return ProviderFetchOutcome(entries: [], isDefinitive: true)
        }

        do {
            if let directAEClient {
                let result = try await directAEClient.queryFinderWindowsResult(timeout: timeout)
                switch result {
                case .confirmedEmpty:
                    return ProviderFetchOutcome(entries: [], isDefinitive: true)
                case .records(let records):
                    let parsed = Self.parseDirectRecords(
                        records,
                        bundleIdentifier: Self.bundleIdentifier,
                        fileSystem: fileSystem
                    )
                    return ProviderFetchOutcome(entries: parsed, isDefinitive: true)
                }
            }

            let output = try await executor.execute(
                source: Self.appleScriptSource,
                targetBundleIdentifier: Self.bundleIdentifier,
                timeout: timeout
            )
            let entries = Self.parseAppleScriptOutput(
                output,
                bundleIdentifier: Self.bundleIdentifier,
                fileSystem: fileSystem
            )
            if !entries.isEmpty {
                return ProviderFetchOutcome(entries: entries, isDefinitive: true)
            }
            // Safety net for legacy AppleScript path: if AppleScript returned 0 usable folders
            // while Finder is running, check AXUIElement.
            let axEntries = fetchViaAccessibility(instances: runningInstances)
            return ProviderFetchOutcome(entries: axEntries, isDefinitive: !axEntries.isEmpty)
        } catch is CancellationError {
            FOSLogger.providers.debug("Finder fetch cancelled")
            return ProviderFetchOutcome(entries: [], isDefinitive: false)
        } catch let error as AppleScriptError {
            guard error.shouldFallbackToAccessibility else {
                FOSLogger.providers.debug("Finder AppleEvent aborted without AX fallback: \(error.localizedDescription)")
                return ProviderFetchOutcome(entries: [], isDefinitive: false)
            }
            FOSLogger.providers.info("Finder AppleEvent unavailable (\(error.localizedDescription)); falling back to AXUIElement")
            let axEntries = fetchViaAccessibility(instances: runningInstances)
            return ProviderFetchOutcome(entries: axEntries, isDefinitive: !axEntries.isEmpty)
        } catch {
            FOSLogger.providers.warning("Finder AppleEvent failed (\(error.localizedDescription)); falling back to AXUIElement")
            let axEntries = fetchViaAccessibility(instances: runningInstances)
            return ProviderFetchOutcome(entries: axEntries, isDefinitive: !axEntries.isEmpty)
        }
    }

    // MARK: - AX Fallback

    private func fetchViaAccessibility(instances: [RunningAppInstance]) -> [FolderEntry] {
        var allCandidates: [AXWindowFolderCandidate] = []
        for instance in instances {
            let candidates = axReader.readWindowFolders(
                processIdentifier: instance.processIdentifier,
                mode: .finderStandardWindows
            )
            allCandidates.append(contentsOf: candidates)
        }
        return Self.parseAXCandidates(
            allCandidates,
            bundleIdentifier: Self.bundleIdentifier,
            fileSystem: fileSystem
        )
    }

    // MARK: - Pure Parsers (Unit-Testable)

    /// Converts direct CoreServices AppleEvent Finder window records into deduplicated,
    /// front-to-back `FolderEntry` items using identical normalization and virtual-location rules.
    public static func parseDirectRecords(
        _ records: [DirectFinderWindowRecord],
        bundleIdentifier: String = FinderProvider.bundleIdentifier,
        fileSystem: any FileSystemChecking = SystemFileSystemChecker.shared,
        homeDirectory: String = NSHomeDirectory()
    ) -> [FolderEntry] {
        guard !records.isEmpty else { return [] }
        let us = ProviderWireFormat.fieldSeparator
        let rs = ProviderWireFormat.recordSeparator
        let encoded = records.map { rec in
            "\(rec.windowIndex)\(us)\(rec.rawLocation)\(us)\(rec.windowTitle ?? "")"
        }.joined(separator: rs)
        return parseAppleScriptOutput(
            encoded,
            bundleIdentifier: bundleIdentifier,
            fileSystem: fileSystem,
            homeDirectory: homeDirectory
        )
    }

    /// Parses Finder AppleScript output (`windowIndex \u{1F} rawLocation \u{1F} windowTitle` records
    /// separated by `\u{1E}` or newlines) into deduplicated, front-to-back `FolderEntry` items.
    public static func parseAppleScriptOutput(
        _ output: String,
        bundleIdentifier: String = FinderProvider.bundleIdentifier,
        fileSystem: any FileSystemChecking = SystemFileSystemChecker.shared,
        homeDirectory: String = NSHomeDirectory()
    ) -> [FolderEntry] {
        guard !output.isEmpty else { return [] }

        let rawRecords: [Substring]
        if output.contains(ProviderWireFormat.recordSeparator) {
            rawRecords = output.split(separator: Character(ProviderWireFormat.recordSeparator), omittingEmptySubsequences: true)
        } else {
            rawRecords = output.split(whereSeparator: \.isNewline)
        }

        struct ParsedRecord {
            let windowIndex: Int
            let emissionOrder: Int
            let url: URL
            let normalizedPath: String
            let windowTitle: String?
            let isActive: Bool
        }

        var parsed: [ParsedRecord] = []
        parsed.reserveCapacity(rawRecords.count)

        for (order, record) in rawRecords.enumerated() {
            let fields = record.split(
                separator: Character(ProviderWireFormat.fieldSeparator),
                omittingEmptySubsequences: false
            )
            guard fields.count >= 2 else { continue }

            let indexText = fields[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let rawLocation = String(fields[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            let rawTitle = fields.count >= 3
                ? String(fields[2]).trimmingCharacters(in: .whitespacesAndNewlines)
                : ""

            guard let url = FolderPathNormalizer.resolveLocalDirectoryURL(
                from: rawLocation,
                mode: .fileURLOrPOSIX,
                fileSystem: fileSystem,
                homeDirectory: homeDirectory,
                excludeVirtualFinderLocations: true
            ) else {
                continue
            }

            let windowIndex = Int(indexText) ?? (order + 1)
            let normalizedPath = FolderEntry.normalizePath(url.path(percentEncoded: false))
            parsed.append(
                ParsedRecord(
                    windowIndex: windowIndex,
                    emissionOrder: order,
                    url: url,
                    normalizedPath: normalizedPath,
                    windowTitle: rawTitle.isEmpty ? nil : rawTitle,
                    isActive: windowIndex == 1
                )
            )
        }

        // Preserve front-to-back ordering by Finder window index (1 = frontmost), stable on emission order.
        parsed.sort { lhs, rhs in
            if lhs.windowIndex != rhs.windowIndex {
                return lhs.windowIndex < rhs.windowIndex
            }
            return lhs.emissionOrder < rhs.emissionOrder
        }

        var entries: [FolderEntry] = []
        var indexByPath: [String: Int] = [:]

        for item in parsed {
            if let existingIdx = indexByPath[item.normalizedPath] {
                if item.isActive && !entries[existingIdx].isActive {
                    entries[existingIdx] = entries[existingIdx].merging(secondarySource: .finder, isActive: true)
                }
                continue
            }

            let rank = entries.count
            indexByPath[item.normalizedPath] = rank
            entries.append(
                FolderEntry(
                    url: item.url,
                    source: .finder,
                    sourceBundleID: bundleIdentifier,
                    windowTitle: item.windowTitle,
                    isActive: item.isActive,
                    rank: rank
                )
            )
        }

        return entries
    }

    /// Converts AX fallback window candidates into deduplicated `FolderEntry` items.
    public static func parseAXCandidates(
        _ candidates: [AXWindowFolderCandidate],
        bundleIdentifier: String = FinderProvider.bundleIdentifier,
        fileSystem: any FileSystemChecking = SystemFileSystemChecker.shared,
        homeDirectory: String = NSHomeDirectory()
    ) -> [FolderEntry] {
        var entries: [FolderEntry] = []
        var indexByPath: [String: Int] = [:]

        for candidate in candidates {
            guard let url = FolderPathNormalizer.resolveLocalDirectoryURL(
                from: candidate.rawLocation,
                mode: .fileURLOrPOSIX,
                fileSystem: fileSystem,
                homeDirectory: homeDirectory,
                excludeVirtualFinderLocations: true
            ) else {
                continue
            }

            let normalizedPath = FolderEntry.normalizePath(url.path(percentEncoded: false))
            if let existingIdx = indexByPath[normalizedPath] {
                if candidate.isActive && !entries[existingIdx].isActive {
                    entries[existingIdx] = entries[existingIdx].merging(secondarySource: .finder, isActive: true)
                }
                continue
            }

            let rank = entries.count
            indexByPath[normalizedPath] = rank
            let title = candidate.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
            entries.append(
                FolderEntry(
                    url: url,
                    source: .finder,
                    sourceBundleID: bundleIdentifier,
                    windowTitle: (title?.isEmpty == false) ? title : nil,
                    isActive: candidate.isActive,
                    rank: rank
                )
            )
        }

        return entries
    }

    // MARK: - Verified AppleScript

    /// AppleScript verified against macOS `Finder.sdef` (`osacompile` + `osadecompile`).
    ///
    /// IMPORTANT: Finder's SDEF defines hyphenated class names (`trash-object`, `computer-object`,
    /// `desktop-object`) which AppleScript parses as subtraction (`trash - object`, `(system attribute) - object`,
    /// `desktop - object`) throwing runtime error `-2753` ("The variable object is not defined") on every window.
    /// Using the exact raw four-char AppleEvent class codes (`«class ctrs»`, `«class ccmp»`, `«class cdsk»`)
    /// avoids the parser bug completely and is locale-independent.
    public static let appleScriptSource: String = #"""
set rs to character id 30
set us to character id 31
set outputRows to {}
with timeout of 2 seconds
    tell application id "com.apple.finder"
        set batchSucceeded to false
        try
            set winURLs to URL of target of every Finder window
            set winCount to count of winURLs
            if winCount is 0 then
                set batchSucceeded to true
            else
                set winNames to name of every Finder window
                set winIndices to index of every Finder window
                repeat with i from 1 to winCount
                    set u to (item i of winURLs) as text
                    if u is not "" and u is not "missing value" then
                        set wIdx to i
                        try
                            set wIdx to item i of winIndices
                        end try
                        set wName to ""
                        try
                            set wName to (item i of winNames) as text
                            if wName is "missing value" then set wName to ""
                        end try
                        set end of outputRows to ((wIdx as text) & us & u & us & wName)
                    end if
                end repeat
                set batchSucceeded to true
            end if
        end try

        if not batchSucceeded then
            set wins to every Finder window
            set fallbackIdx to 0
            repeat with w in wins
                set fallbackIdx to fallbackIdx + 1
                try
                    set wIndex to fallbackIdx
                    try
                        set wIndex to index of w
                    end try
                    set wName to ""
                    try
                        set wName to name of w as text
                        if wName is "missing value" then set wName to ""
                    end try
                    set t to target of w
                    set tClass to class of t
                    set rawPath to ""
                    if tClass is «class ctrs» or tClass is «class ccmp» then
                        set rawPath to ""
                    else if tClass is «class cdsk» then
                        set rawPath to "~/Desktop"
                    else
                        try
                            set rawPath to URL of t as text
                            if rawPath is "missing value" then set rawPath to ""
                        on error
                            set rawPath to ""
                        end try
                        if rawPath is "" then
                            try
                                set rawPath to POSIX path of (t as alias)
                            on error
                                set rawPath to ""
                            end try
                        end if
                    end if
                    if rawPath is not "" then
                        set end of outputRows to ((wIndex as text) & us & rawPath & us & wName)
                    end if
                on error
                    -- Skip Recents, AirDrop, smart folders, or disconnected volumes without aborting
                end try
            end repeat
        end if
    end tell
end timeout
set AppleScript's text item delimiters to rs
set resultText to outputRows as text
set AppleScript's text item delimiters to ""
return resultText
"""#
}
