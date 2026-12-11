import Foundation

/// Reads currently open QSpace / QSpace Pro windows, panes, and tabs
/// (`com.jinghaoshe.qspace.pro` and `com.jinghaoshe.qspace`).
///
/// Strategy:
/// 1. Detect whichever variant(s) are installed/running via `ApplicationQuerying`.
///    If neither is running, return `[]` immediately (never auto-launch QSpace).
///    If both Pro and Standard are running simultaneously, query both and merge.
/// 2. Primary: AppleScript targeting verified `QSpace.sdef` (`QSpa` suite):
///    `every window` -> `activated pane` first (`isActive = true` on frontmost window),
///    then remaining `every pane`, then `activated pane`'s `every tab`, then remaining panes' `every tab`,
///    reading `urlstr` and `name` of `root item`.
/// 3. Strictly filter to local `file://` directory URLs (skip `ftp://`, `sftp://`, `smb://`, `qs://`, non-directories).
/// 4. Fallback: `AXUIElement` inspection (`kAXDocumentAttribute` and path-bar elements) when Automation TCC fails.
public struct QSpaceProvider: DetailedFileManagerProvider {
    public static let proBundleIdentifier = "com.jinghaoshe.qspace.pro"
    public static let standardBundleIdentifier = "com.jinghaoshe.qspace"
    public static let bundleIdentifiers: [String] = FileManagerKind.qspace.bundleIdentifiers

    public let kind: FileManagerKind = .qspace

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
        appQuery.isAnyInstalled(bundleIdentifiers: Self.bundleIdentifiers)
    }

    public var isRunning: Bool {
        appQuery.isAnyRunning(bundleIdentifiers: Self.bundleIdentifiers)
    }

    /// Running QSpace bundle identifiers in deterministic preference order (Pro first, then Standard).
    public var runningBundleIdentifiers: [String] {
        Self.bundleIdentifiers.filter { appQuery.isRunning(bundleIdentifier: $0) }
    }

    public func fetchOpenFolders() async -> [FolderEntry] {
        await fetchOpenFoldersDetailed().entries
    }

    public func fetchOpenFoldersDetailed() async -> ProviderFetchOutcome {
        let runningVariants: [(bundleID: String, instances: [RunningAppInstance])] = Self.bundleIdentifiers.compactMap { id in
            let instances = appQuery.runningInstances(bundleIdentifier: id)
            return instances.isEmpty ? nil : (id, instances)
        }

        guard !runningVariants.isEmpty else {
            return ProviderFetchOutcome(entries: [], isDefinitive: true)
        }

        if runningVariants.count == 1 {
            let variant = runningVariants[0]
            return await fetchVariantDetailed(bundleID: variant.bundleID, instances: variant.instances)
        }

        // Both QSpace Pro and QSpace Standard are running: query both and merge deterministically.
        var combined: [FolderEntry] = []
        var allDefinitive = true
        for variant in runningVariants {
            let outcome = await fetchVariantDetailed(bundleID: variant.bundleID, instances: variant.instances)
            combined.append(contentsOf: outcome.entries)
            if !outcome.isDefinitive {
                allDefinitive = false
            }
        }
        let merged = Self.deduplicateAndRank(combined)
        return ProviderFetchOutcome(entries: merged, isDefinitive: allDefinitive || !merged.isEmpty)
    }

    // MARK: - Single Variant Fetch

    private func fetchVariantDetailed(
        bundleID: String,
        instances: [RunningAppInstance]
    ) async -> ProviderFetchOutcome {
        do {
            if let directAEClient {
                let result = try await directAEClient.queryQSpaceFoldersResult(
                    bundleIdentifier: bundleID,
                    timeout: timeout
                )
                switch result {
                case .confirmedEmpty:
                    return ProviderFetchOutcome(entries: [], isDefinitive: true)
                case .records(let records):
                    // Even if all returned URLs were remote (`sftp://`/`smb://`) and filtered out,
                    // DirectAE succeeded definitively — never trigger 220-node AX traversal.
                    let parsed = Self.parseDirectRecords(
                        records,
                        bundleIdentifier: bundleID,
                        fileSystem: fileSystem
                    )
                    return ProviderFetchOutcome(entries: parsed, isDefinitive: true)
                }
            }

            let output = try await executor.execute(
                source: Self.appleScriptSource(forBundleIdentifier: bundleID),
                targetBundleIdentifier: bundleID,
                timeout: timeout
            )
            let entries = Self.parseAppleScriptOutput(
                output,
                bundleIdentifier: bundleID,
                fileSystem: fileSystem
            )
            if !entries.isEmpty {
                return ProviderFetchOutcome(entries: entries, isDefinitive: true)
            }
            // Safety net for legacy AppleScript path: if AppleScript returned 0 usable folders
            // while QSpace is running, fall back to zero-TCC AXUIElement inspection.
            let axEntries = fetchViaAccessibility(bundleID: bundleID, instances: instances)
            return ProviderFetchOutcome(entries: axEntries, isDefinitive: !axEntries.isEmpty)
        } catch is CancellationError {
            FOSLogger.providers.debug("QSpace (\(bundleID)) fetch cancelled")
            return ProviderFetchOutcome(entries: [], isDefinitive: false)
        } catch let error as AppleScriptError {
            guard error.shouldFallbackToAccessibility else {
                FOSLogger.providers.debug("QSpace (\(bundleID)) AppleEvent aborted without AX fallback: \(error.localizedDescription)")
                return ProviderFetchOutcome(entries: [], isDefinitive: false)
            }
            FOSLogger.providers.info("QSpace (\(bundleID)) AppleEvent unavailable (\(error.localizedDescription)); falling back to AXUIElement")
            let axEntries = fetchViaAccessibility(bundleID: bundleID, instances: instances)
            return ProviderFetchOutcome(entries: axEntries, isDefinitive: !axEntries.isEmpty)
        } catch {
            FOSLogger.providers.warning("QSpace (\(bundleID)) AppleEvent failed (\(error.localizedDescription)); falling back to AXUIElement")
            let axEntries = fetchViaAccessibility(bundleID: bundleID, instances: instances)
            return ProviderFetchOutcome(entries: axEntries, isDefinitive: !axEntries.isEmpty)
        }
    }

    private func fetchViaAccessibility(
        bundleID: String,
        instances: [RunningAppInstance]
    ) -> [FolderEntry] {
        var allCandidates: [AXWindowFolderCandidate] = []
        for instance in instances {
            let candidates = axReader.readWindowFolders(
                processIdentifier: instance.processIdentifier,
                mode: .documentAndPathElements
            )
            allCandidates.append(contentsOf: candidates)
        }
        return Self.parseAXCandidates(
            allCandidates,
            bundleIdentifier: bundleID,
            fileSystem: fileSystem
        )
    }

    // MARK: - Pure Parsers (Unit-Testable)

    /// Converts direct CoreServices AppleEvent QSpace records into deduplicated, priority-ordered
    /// `FolderEntry` items using identical local-`file://` validation and ranking rules.
    public static func parseDirectRecords(
        _ records: [DirectQSpaceFolderRecord],
        bundleIdentifier: String = QSpaceProvider.proBundleIdentifier,
        fileSystem: any FileSystemChecking = SystemFileSystemChecker.shared,
        homeDirectory: String = NSHomeDirectory()
    ) -> [FolderEntry] {
        guard !records.isEmpty else { return [] }
        let us = ProviderWireFormat.fieldSeparator
        let rs = ProviderWireFormat.recordSeparator
        let encoded = records.map { rec in
            let activeFlag = rec.isActive ? "1" : "0"
            return "\(rec.windowIndex)\(us)\(activeFlag)\(us)\(rec.role)\(us)\(rec.rawURL)\(us)\(rec.itemName ?? "")\(us)\(rec.windowTitle ?? "")"
        }.joined(separator: rs)
        return parseAppleScriptOutput(
            encoded,
            bundleIdentifier: bundleIdentifier,
            fileSystem: fileSystem,
            homeDirectory: homeDirectory
        )
    }

    /// Parses QSpace AppleScript output into deduplicated, priority-ordered `FolderEntry` items.
    ///
    /// Wire record format (`\u{1F}` fields, `\u{1E}` records):
    /// `windowIndex \u{1F} isActiveFlag \u{1F} role \u{1F} urlstr \u{1F} itemName \u{1F} windowTitle`
    ///
    /// Strictly accepts local `file://` directory URLs only (rejects `ftp://`, `sftp://`,
    /// `smb://`, `qs://`, remote hosts, and non-directories).
    public static func parseAppleScriptOutput(
        _ output: String,
        bundleIdentifier: String = QSpaceProvider.proBundleIdentifier,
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
            let rolePriority: Int
            let emissionOrder: Int
            let isActive: Bool
            let url: URL
            let normalizedPath: String
            let windowTitle: String?
        }

        var parsed: [ParsedRecord] = []
        parsed.reserveCapacity(rawRecords.count)

        for (order, record) in rawRecords.enumerated() {
            let fields = record.split(
                separator: Character(ProviderWireFormat.fieldSeparator),
                omittingEmptySubsequences: false
            )
            guard fields.count >= 4 else { continue }

            let windowIndex = Int(fields[0].trimmingCharacters(in: .whitespacesAndNewlines)) ?? (order + 1)
            let activeFlag = fields[1].trimmingCharacters(in: .whitespacesAndNewlines)

            let role: String
            let rawURL: String
            let itemName: String
            let windowTitle: String

            if fields.count >= 6 {
                role = String(fields[2]).trimmingCharacters(in: .whitespacesAndNewlines)
                rawURL = String(fields[3]).trimmingCharacters(in: .whitespacesAndNewlines)
                itemName = String(fields[4]).trimmingCharacters(in: .whitespacesAndNewlines)
                windowTitle = String(fields[5]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if fields.count == 5 {
                role = String(fields[2]).trimmingCharacters(in: .whitespacesAndNewlines)
                rawURL = String(fields[3]).trimmingCharacters(in: .whitespacesAndNewlines)
                itemName = ""
                windowTitle = String(fields[4]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                // Compact 4-field fallback: windowIndex, activeFlag, urlstr, windowTitle
                role = "active_pane"
                rawURL = String(fields[2]).trimmingCharacters(in: .whitespacesAndNewlines)
                itemName = ""
                windowTitle = String(fields[3]).trimmingCharacters(in: .whitespacesAndNewlines)
            }

            guard let url = FolderPathNormalizer.resolveLocalDirectoryURL(
                from: rawURL,
                mode: .fileURLOnly,
                fileSystem: fileSystem,
                homeDirectory: homeDirectory
            ) else {
                continue
            }

            let isActive = (activeFlag == "1" || activeFlag.lowercased() == "true")
            let normalizedPath = FolderEntry.normalizePath(url.path(percentEncoded: false))
            let resolvedTitle = !windowTitle.isEmpty ? windowTitle : (!itemName.isEmpty ? itemName : nil)

            parsed.append(
                ParsedRecord(
                    windowIndex: windowIndex,
                    rolePriority: Self.rolePriority(for: role),
                    emissionOrder: order,
                    isActive: isActive,
                    url: url,
                    normalizedPath: normalizedPath,
                    windowTitle: resolvedTitle
                )
            )
        }

        // Priority: front-to-back window -> active pane -> other panes -> active pane tabs -> other pane tabs.
        parsed.sort { lhs, rhs in
            if lhs.windowIndex != rhs.windowIndex {
                return lhs.windowIndex < rhs.windowIndex
            }
            if lhs.rolePriority != rhs.rolePriority {
                return lhs.rolePriority < rhs.rolePriority
            }
            return lhs.emissionOrder < rhs.emissionOrder
        }

        var entries: [FolderEntry] = []
        var indexByPath: [String: Int] = [:]

        for item in parsed {
            if let existingIdx = indexByPath[item.normalizedPath] {
                if item.isActive && !entries[existingIdx].isActive {
                    entries[existingIdx] = entries[existingIdx].merging(secondarySource: .qspace, isActive: true)
                }
                continue
            }

            let rank = entries.count
            indexByPath[item.normalizedPath] = rank
            entries.append(
                FolderEntry(
                    url: item.url,
                    source: .qspace,
                    sourceBundleID: bundleIdentifier,
                    windowTitle: item.windowTitle,
                    isActive: item.isActive,
                    rank: rank
                )
            )
        }

        return entries
    }

    /// Converts AX fallback candidates (document URLs or path-bar text) into `FolderEntry` items.
    public static func parseAXCandidates(
        _ candidates: [AXWindowFolderCandidate],
        bundleIdentifier: String = QSpaceProvider.proBundleIdentifier,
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
                homeDirectory: homeDirectory
            ) else {
                continue
            }

            let normalizedPath = FolderEntry.normalizePath(url.path(percentEncoded: false))
            if let existingIdx = indexByPath[normalizedPath] {
                if candidate.isActive && !entries[existingIdx].isActive {
                    entries[existingIdx] = entries[existingIdx].merging(secondarySource: .qspace, isActive: true)
                }
                continue
            }

            let rank = entries.count
            indexByPath[normalizedPath] = rank
            let title = candidate.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
            entries.append(
                FolderEntry(
                    url: url,
                    source: .qspace,
                    sourceBundleID: bundleIdentifier,
                    windowTitle: (title?.isEmpty == false) ? title : nil,
                    isActive: candidate.isActive,
                    rank: rank
                )
            )
        }

        return entries
    }

    private static func rolePriority(for role: String) -> Int {
        switch role.lowercased() {
        case "active_pane", "window":
            return 0
        case "pane":
            return 1
        case "active_pane_tab":
            return 2
        case "pane_tab", "tab":
            return 3
        default:
            return 4
        }
    }

    private static func deduplicateAndRank(_ entries: [FolderEntry]) -> [FolderEntry] {
        let sorted = entries.enumerated().sorted { lhs, rhs in
            if lhs.element.isActive != rhs.element.isActive {
                return lhs.element.isActive
            }
            return lhs.offset < rhs.offset
        }

        var result: [FolderEntry] = []
        var indexByPath: [String: Int] = [:]

        for (_, entry) in sorted {
            if let existingIdx = indexByPath[entry.path] {
                if entry.isActive && !result[existingIdx].isActive {
                    result[existingIdx] = result[existingIdx].merging(secondarySource: .qspace, isActive: true)
                }
                continue
            }
            let rank = result.count
            indexByPath[entry.path] = rank
            result.append(
                FolderEntry(
                    url: entry.url,
                    displayName: entry.displayName,
                    source: .qspace,
                    sourceBundleID: entry.sourceBundleID,
                    windowTitle: entry.windowTitle,
                    isActive: entry.isActive,
                    rank: rank,
                    secondarySources: entry.secondarySources,
                    timestamp: entry.timestamp
                )
            )
        }

        return result
    }

    // MARK: - Verified QSpace.sdef AppleScript

    /// Generates QSpace AppleScript verified against `QSpace.sdef` (`QSpa` suite) for the given bundle ID.
    ///
    /// Critical empirical invariants verified live against QSpace Pro v5.0.2 (`com.jinghaoshe.qspace.pro`):
    /// 1. `QSpace.sdef` declares TWO classes named `window`:
    ///    - `Standard Suite` -> `«class cwin»` (`NSWindow` / `orderedWindows`)
    ///    - `QSpace Suite`   -> `«class WinD»` (`ASWindow` / `workspaceWindows`)
    ///    Using explicit raw four-char codes (`«class WinD»`, `«property AtPn»`, `«property RtIt»`,
    ///    `«class PanE»`, `«class QsTb»`, `«property UlSr»`) avoids binding to `cwin`.
    /// 2. `root item` (`«property RtIt»`) and `activated pane` (`«property AtPn»`) are Cocoa Scripting
    ///    **properties**, NOT elements. Assigning `set xRoot to «property RtIt» of x` and then reading
    ///    `«property UlSr» of xRoot` throws runtime error `-10008` ("The specified object is a property,
    ///    not an element"). Every `UlSr` / `name` / `id` lookup MUST chain directly through `«property RtIt»`
    ///    or `«property AtPn»` in a single AppleEvent specifier expression.
    /// 3. Batch list queries (`«property UlSr» of «property RtIt» of every «class PanE» of every «class WinD»`)
    ///    extract all windows, panes, and tabs in ~5 AppleEvents total, with a chained per-window/per-pane
    ///    fallback if any window contains an unresolvable virtual pane.
    public static func appleScriptSource(forBundleIdentifier bundleIdentifier: String) -> String {
        let escapedBundleID = bundleIdentifier
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")

        return """
set rs to character id 30
set us to character id 31
set outputRows to {}
with timeout of 2 seconds
    tell application id "\(escapedBundleID)"
        set winNames to {}
        try
            set winNames to name of every «class WinD»
        end try
        set winCount to count of winNames
        if winCount is 0 then
            try
                set winCount to count of every «class WinD»
            end try
        end if
        if winCount > 0 then
            set batchSucceeded to false
            try
                set winActivePaneIDs to {}
                try
                    set winActivePaneIDs to id of «property AtPn» of every «class WinD»
                end try
                set paneIDsByWin to id of every «class PanE» of every «class WinD»
                set paneURLsByWin to «property UlSr» of «property RtIt» of every «class PanE» of every «class WinD»
                set tabURLsByWin to {}
                try
                    set tabURLsByWin to «property UlSr» of «property RtIt» of every «class QsTb» of every «class PanE» of every «class WinD»
                end try
                repeat with wIdx from 1 to winCount
                    set wName to ""
                    try
                        set wName to (item wIdx of winNames) as text
                        if wName is "missing value" then set wName to ""
                    end try
                    set apId to ""
                    try
                        set apId to (item wIdx of winActivePaneIDs) as text
                        if apId is "missing value" then set apId to ""
                    end try
                    set pIDs to item wIdx of paneIDsByWin
                    set pURLs to item wIdx of paneURLsByWin
                    set pCount to count of pURLs
                    repeat with pIdx from 1 to pCount
                        set pId to (item pIdx of pIDs) as text
                        set pURL to (item pIdx of pURLs) as text
                        if pURL is not "" and pURL is not "missing value" then
                            if pId is apId or (apId is "" and pIdx is 1) then
                                if wIdx is 1 then
                                    set activeFlag to "1"
                                else
                                    set activeFlag to "0"
                                end if
                                set end of outputRows to ((wIdx as text) & us & activeFlag & us & "active_pane" & us & pURL & us & "" & us & wName)
                            else
                                set end of outputRows to ((wIdx as text) & us & "0" & us & "pane" & us & pURL & us & "" & us & wName)
                            end if
                        end if
                    end repeat
                    try
                        set tURLsByPane to item wIdx of tabURLsByWin
                        repeat with pIdx from 1 to (count of tURLsByPane)
                            set pId to (item pIdx of pIDs) as text
                            if pId is apId or (apId is "" and pIdx is 1) then
                                set roleTag to "active_pane_tab"
                            else
                                set roleTag to "pane_tab"
                            end if
                            set tURLs to item pIdx of tURLsByPane
                            repeat with tIdx from 1 to (count of tURLs)
                                set tURL to (item tIdx of tURLs) as text
                                if tURL is not "" and tURL is not "missing value" then
                                    set end of outputRows to ((wIdx as text) & us & "0" & us & roleTag & us & tURL & us & "" & us & wName)
                                end if
                            end repeat
                        end repeat
                    end try
                end repeat
                set batchSucceeded to ((count of outputRows) > 0)
            end try

            if not batchSucceeded then
                set winURLsFallback to {}
                try
                    set winURLsFallback to «property UlSr» of «property RtIt» of every «class WinD»
                end try
                repeat with wIdx from 1 to winCount
                    try
                        set wName to ""
                        try
                            set wName to (name of «class WinD» wIdx) as text
                            if wName is "missing value" then set wName to ""
                        end try
                        set apId to ""
                        try
                            set apId to (id of «property AtPn» of «class WinD» wIdx) as text
                            if apId is "missing value" then set apId to ""
                        end try
                        set emittedActive to false
                        set pCount to 0
                        try
                            set pCount to count of every «class PanE» of «class WinD» wIdx
                        end try
                        repeat with pIdx from 1 to pCount
                            try
                                set pId to ""
                                try
                                    set pId to (id of «class PanE» pIdx of «class WinD» wIdx) as text
                                end try
                                set pURL to ""
                                try
                                    set pURL to («property UlSr» of «property RtIt» of «class PanE» pIdx of «class WinD» wIdx) as text
                                    if pURL is "missing value" then set pURL to ""
                                end try
                                set pItemName to ""
                                try
                                    set pItemName to (name of «property RtIt» of «class PanE» pIdx of «class WinD» wIdx) as text
                                    if pItemName is "missing value" then set pItemName to ""
                                end try
                                if pURL is not "" then
                                    if pId is apId or (apId is "" and pIdx is 1) then
                                        if wIdx is 1 then
                                            set activeFlag to "1"
                                        else
                                            set activeFlag to "0"
                                        end if
                                        set end of outputRows to ((wIdx as text) & us & activeFlag & us & "active_pane" & us & pURL & us & pItemName & us & wName)
                                        set emittedActive to true
                                    else
                                        set end of outputRows to ((wIdx as text) & us & "0" & us & "pane" & us & pURL & us & pItemName & us & wName)
                                    end if
                                end if
                                set tCount to 0
                                try
                                    set tCount to count of every «class QsTb» of «class PanE» pIdx of «class WinD» wIdx
                                end try
                                repeat with tIdx from 1 to tCount
                                    try
                                        set tURL to («property UlSr» of «property RtIt» of «class QsTb» tIdx of «class PanE» pIdx of «class WinD» wIdx) as text
                                        if tURL is not "" and tURL is not "missing value" then
                                            if pId is apId or (apId is "" and pIdx is 1) then
                                                set roleTag to "active_pane_tab"
                                            else
                                                set roleTag to "pane_tab"
                                            end if
                                            set end of outputRows to ((wIdx as text) & us & "0" & us & roleTag & us & tURL & us & "" & us & wName)
                                        end if
                                    end try
                                end repeat
                            end try
                        end repeat
                        if not emittedActive then
                            set wURL to ""
                            try
                                set wURL to (item wIdx of winURLsFallback) as text
                                if wURL is "missing value" then set wURL to ""
                            end try
                            if wURL is "" then
                                try
                                    set wURL to («property UlSr» of «property RtIt» of «class WinD» wIdx) as text
                                    if wURL is "missing value" then set wURL to ""
                                end try
                            end if
                            if wURL is not "" then
                                if wIdx is 1 then
                                    set activeFlag to "1"
                                else
                                    set activeFlag to "0"
                                end if
                                set end of outputRows to ((wIdx as text) & us & activeFlag & us & "window" & us & wURL & us & "" & us & wName)
                            end if
                        end if
                    end try
                end repeat
            end if
        end if
    end tell
end timeout
set AppleScript's text item delimiters to rs
set resultText to outputRows as text
set AppleScript's text item delimiters to ""
return resultText
"""
    }
}
