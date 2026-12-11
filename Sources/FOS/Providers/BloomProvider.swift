import Foundation

/// Reads currently open Bloom file manager windows, panes, and tabs (`com.asiafu.Bloom`).
///
/// Strategy:
/// 1. Guard with `ApplicationQuerying` so Bloom is never auto-launched when closed.
/// 2. Primary: AppleScript querying `every window` (`name`, `rootURL` with fallback `rootPath`),
///    plus `every pane of w`, `every tab of w`, and `every pane of t`. Automatically falls back
///    to `rootURL`-only / window-only AppleScript variants if an older Bloom SDEF lacks `rootPath`
///    or pane/tab classes at compile time (`-2740`/`-2741`).
/// 3. Normalizes both `"file:///..."` URLs and raw POSIX `"/Users/..."` / `"~/..."` strings into
///    existing local directory URLs in priority order (front window active -> panes -> tabs -> back windows).
/// 4. Fallback: `AXUIElement` inspection (`kAXDocumentAttribute` + path/title text starting with `/` or `~`).
public struct BloomProvider: DetailedFileManagerProvider {
    public static let bundleIdentifier = "com.asiafu.Bloom"

    public let kind: FileManagerKind = .bloom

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

        // Fast zero-OSA Direct CoreServices AppleEvent path (avoids 120–190ms `/usr/bin/osascript` spawn).
        if let directAEClient {
            do {
                if let directResult = try await directAEClient.queryBloomFoldersResult(timeout: timeout) {
                    switch directResult {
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
            } catch is CancellationError {
                FOSLogger.providers.debug("Bloom DirectAE fetch cancelled")
                return ProviderFetchOutcome(entries: [], isDefinitive: false)
            } catch let error as AppleScriptError {
                switch error {
                case .cancelled, .applicationNotRunning:
                    FOSLogger.providers.debug("Bloom DirectAE aborted without fallback: \(error.localizedDescription)")
                    return ProviderFetchOutcome(entries: [], isDefinitive: false)
                case .permissionDenied, .requiresUserConsent, .timedOut:
                    FOSLogger.providers.info("Bloom DirectAE unavailable (\(error.localizedDescription)); falling back to AXUIElement")
                    let axEntries = fetchViaAccessibility(instances: runningInstances)
                    return ProviderFetchOutcome(entries: axEntries, isDefinitive: !axEntries.isEmpty)
                case .compilationFailed, .executionFailed:
                    FOSLogger.providers.info("Bloom DirectAE execution fallback (\(error.localizedDescription)); trying AppleScript compatibility scripts")
                }
            } catch {
                FOSLogger.providers.info("Bloom DirectAE error (\(error.localizedDescription)); trying AppleScript compatibility scripts")
            }
        }

        let scripts = [
            Self.fullAppleScriptSource,
            Self.rootURLOnlyAppleScriptSource,
            Self.minimalWindowAppleScriptSource
        ]

        var appleScriptSucceeded = false
        for (idx, scriptSource) in scripts.enumerated() {
            do {
                let output = try await executor.execute(
                    source: scriptSource,
                    targetBundleIdentifier: Self.bundleIdentifier,
                    timeout: timeout
                )
                appleScriptSucceeded = true
                let entries = Self.parseAppleScriptOutput(
                    output,
                    bundleIdentifier: Self.bundleIdentifier,
                    fileSystem: fileSystem
                )
                if !entries.isEmpty {
                    return ProviderFetchOutcome(entries: entries, isDefinitive: true)
                }
                break
            } catch is CancellationError {
                FOSLogger.providers.debug("Bloom fetch cancelled")
                return ProviderFetchOutcome(entries: [], isDefinitive: false)
            } catch let error as AppleScriptError {
                if case .compilationFailed = error, idx < scripts.count - 1 {
                    FOSLogger.providers.debug("Bloom AppleScript variant \(idx) failed compilation (\(error.localizedDescription)); trying compatibility script")
                    continue
                }
                guard error.shouldFallbackToAccessibility else {
                    FOSLogger.providers.debug("Bloom AppleScript aborted without AX fallback: \(error.localizedDescription)")
                    return ProviderFetchOutcome(entries: [], isDefinitive: false)
                }
                FOSLogger.providers.info("Bloom AppleScript unavailable (\(error.localizedDescription)); falling back to AXUIElement")
                let axEntries = fetchViaAccessibility(instances: runningInstances)
                return ProviderFetchOutcome(entries: axEntries, isDefinitive: !axEntries.isEmpty)
            } catch {
                FOSLogger.providers.warning("Bloom AppleScript failed (\(error.localizedDescription)); falling back to AXUIElement")
                let axEntries = fetchViaAccessibility(instances: runningInstances)
                return ProviderFetchOutcome(entries: axEntries, isDefinitive: !axEntries.isEmpty)
            }
        }

        // If AppleScript compiled & succeeded with empty output (e.g. SDEF property change or 0 windows),
        // perform a fast zero-TCC AX check as a safety net.
        if appleScriptSucceeded {
            let axEntries = fetchViaAccessibility(instances: runningInstances)
            return ProviderFetchOutcome(entries: axEntries, isDefinitive: !axEntries.isEmpty)
        }
        return ProviderFetchOutcome(entries: [], isDefinitive: false)
    }

    // MARK: - AX Fallback

    private func fetchViaAccessibility(instances: [RunningAppInstance]) -> [FolderEntry] {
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
            bundleIdentifier: Self.bundleIdentifier,
            fileSystem: fileSystem
        )
    }

    // MARK: - Pure Parsers (Unit-Testable)

    /// Converts direct CoreServices AppleEvent Bloom records into deduplicated, priority-ordered
    /// `FolderEntry` items using identical local directory validation and ranking rules.
    public static func parseDirectRecords(
        _ records: [DirectBloomFolderRecord],
        bundleIdentifier: String = BloomProvider.bundleIdentifier,
        fileSystem: any FileSystemChecking = SystemFileSystemChecker.shared,
        homeDirectory: String = NSHomeDirectory()
    ) -> [FolderEntry] {
        guard !records.isEmpty else { return [] }
        let us = ProviderWireFormat.fieldSeparator
        let rs = ProviderWireFormat.recordSeparator
        let encoded = records.map { rec in
            let activeFlag = rec.isActive ? "1" : "0"
            return "\(rec.windowIndex)\(us)\(activeFlag)\(us)\(rec.role)\(us)\(rec.rawLocation)\(us)\(rec.itemName ?? "")\(us)\(rec.windowTitle ?? "")"
        }.joined(separator: rs)
        return parseAppleScriptOutput(
            encoded,
            bundleIdentifier: bundleIdentifier,
            fileSystem: fileSystem,
            homeDirectory: homeDirectory
        )
    }

    /// Parses Bloom AppleScript output into deduplicated, priority-ordered `FolderEntry` items.
    ///
    /// Wire record format (`\u{1F}` fields, `\u{1E}` records):
    /// `windowIndex \u{1F} isActiveFlag \u{1F} role \u{1F} rawLocation \u{1F} itemName \u{1F} windowTitle`
    ///
    /// Accepts both `file:///...` URLs and raw POSIX `/Users/...` or `~/...` paths, filtering to
    /// existing local directories and preserving front-window / active-pane priority.
    public static func parseAppleScriptOutput(
        _ output: String,
        bundleIdentifier: String = BloomProvider.bundleIdentifier,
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
            let rawLocation: String
            let itemName: String
            let windowTitle: String

            if fields.count >= 6 {
                role = String(fields[2]).trimmingCharacters(in: .whitespacesAndNewlines)
                rawLocation = String(fields[3]).trimmingCharacters(in: .whitespacesAndNewlines)
                itemName = String(fields[4]).trimmingCharacters(in: .whitespacesAndNewlines)
                windowTitle = String(fields[5]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if fields.count == 5 {
                role = String(fields[2]).trimmingCharacters(in: .whitespacesAndNewlines)
                rawLocation = String(fields[3]).trimmingCharacters(in: .whitespacesAndNewlines)
                itemName = ""
                windowTitle = String(fields[4]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                role = "window"
                rawLocation = String(fields[2]).trimmingCharacters(in: .whitespacesAndNewlines)
                itemName = ""
                windowTitle = String(fields[3]).trimmingCharacters(in: .whitespacesAndNewlines)
            }

            guard let url = FolderPathNormalizer.resolveLocalDirectoryURL(
                from: rawLocation,
                mode: .fileURLOrPOSIX,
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

        // Priority: front-to-back window -> window/active pane -> panes -> tabs -> tab panes.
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
                    entries[existingIdx] = entries[existingIdx].merging(secondarySource: .bloom, isActive: true)
                }
                continue
            }

            let rank = entries.count
            indexByPath[item.normalizedPath] = rank
            entries.append(
                FolderEntry(
                    url: item.url,
                    source: .bloom,
                    sourceBundleID: bundleIdentifier,
                    windowTitle: item.windowTitle,
                    isActive: item.isActive,
                    rank: rank
                )
            )
        }

        return entries
    }

    /// Converts AX fallback window/path-element candidates into deduplicated `FolderEntry` items.
    public static func parseAXCandidates(
        _ candidates: [AXWindowFolderCandidate],
        bundleIdentifier: String = BloomProvider.bundleIdentifier,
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
                    entries[existingIdx] = entries[existingIdx].merging(secondarySource: .bloom, isActive: true)
                }
                continue
            }

            let rank = entries.count
            indexByPath[normalizedPath] = rank
            let title = candidate.windowTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
            entries.append(
                FolderEntry(
                    url: url,
                    source: .bloom,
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
        case "window", "active_pane":
            return 0
        case "pane":
            return 1
        case "tab":
            return 2
        case "tab_pane":
            return 3
        default:
            return 4
        }
    }

    // MARK: - Bloom AppleScript Variants

    /// Full Bloom v1.5.36+ AppleScript (`rootURL` with fallback `rootPath`, windows, panes, tabs, tab panes).
    public static let fullAppleScriptSource: String = #"""
set rs to character id 30
set us to character id 31
set outputRows to {}
with timeout of 2 seconds
    tell application id "com.asiafu.Bloom"
        set ws to every window
        set wIdx to 0
        repeat with w in ws
            set wIdx to wIdx + 1
            try
                set wName to ""
                try
                    set wName to name of w as text
                    if wName is "missing value" then set wName to ""
                end try
                set wLoc to ""
                try
                    set wLoc to rootURL of w as text
                    if wLoc is "missing value" then set wLoc to ""
                end try
                if wLoc is "" then
                    try
                        set wLoc to rootPath of w as text
                        if wLoc is "missing value" then set wLoc to ""
                    end try
                end if
                if wLoc is not "" then
                    if wIdx is 1 then
                        set activeFlag to "1"
                    else
                        set activeFlag to "0"
                    end if
                    set end of outputRows to ((wIdx as text) & us & activeFlag & us & "window" & us & wLoc & us & wName & us & wName)
                end if
                try
                    set wPanes to every pane of w
                    repeat with p in wPanes
                        try
                            set pLoc to ""
                            try
                                set pLoc to rootURL of p as text
                                if pLoc is "missing value" then set pLoc to ""
                            end try
                            if pLoc is "" then
                                try
                                    set pLoc to rootPath of p as text
                                    if pLoc is "missing value" then set pLoc to ""
                                end try
                            end if
                            set pName to wName
                            try
                                set candidateName to name of p as text
                                if candidateName is not "" and candidateName is not "missing value" then set pName to candidateName
                            end try
                            if pLoc is not "" then
                                set end of outputRows to ((wIdx as text) & us & "0" & us & "pane" & us & pLoc & us & pName & us & wName)
                            end if
                        end try
                    end repeat
                end try
                try
                    set wTabs to every tab of w
                    repeat with t in wTabs
                        try
                            set tLoc to ""
                            try
                                set tLoc to rootURL of t as text
                                if tLoc is "missing value" then set tLoc to ""
                            end try
                            if tLoc is "" then
                                try
                                    set tLoc to rootPath of t as text
                                    if tLoc is "missing value" then set tLoc to ""
                                end try
                            end if
                            set tName to wName
                            try
                                set candidateName to name of t as text
                                if candidateName is not "" and candidateName is not "missing value" then set tName to candidateName
                            end try
                            if tLoc is not "" then
                                set end of outputRows to ((wIdx as text) & us & "0" & us & "tab" & us & tLoc & us & tName & us & wName)
                            end if
                            try
                                set tPanes to every pane of t
                                repeat with tp in tPanes
                                    try
                                        set tpLoc to ""
                                        try
                                            set tpLoc to rootURL of tp as text
                                            if tpLoc is "missing value" then set tpLoc to ""
                                        end try
                                        if tpLoc is "" then
                                            try
                                                set tpLoc to rootPath of tp as text
                                                if tpLoc is "missing value" then set tpLoc to ""
                                            end try
                                        end if
                                        set tpName to tName
                                        try
                                            set candidateName to name of tp as text
                                            if candidateName is not "" and candidateName is not "missing value" then set tpName to candidateName
                                        end try
                                        if tpLoc is not "" then
                                            set end of outputRows to ((wIdx as text) & us & "0" & us & "tab_pane" & us & tpLoc & us & tpName & us & wName)
                                        end if
                                    end try
                                end repeat
                            end try
                        end try
                    end repeat
                end try
            on error
                -- Skip unresolvable window
            end try
        end repeat
    end tell
end timeout
set AppleScript's text item delimiters to rs
set resultText to outputRows as text
set AppleScript's text item delimiters to ""
return resultText
"""#

    /// Compatibility AppleScript for Bloom builds prior to v1.5.36 where `rootPath` is absent from the SDEF.
    public static let rootURLOnlyAppleScriptSource: String = #"""
set rs to character id 30
set us to character id 31
set outputRows to {}
with timeout of 2 seconds
    tell application id "com.asiafu.Bloom"
        set ws to every window
        set wIdx to 0
        repeat with w in ws
            set wIdx to wIdx + 1
            try
                set wName to ""
                try
                    set wName to name of w as text
                    if wName is "missing value" then set wName to ""
                end try
                try
                    set wLoc to rootURL of w as text
                    if wLoc is not "" and wLoc is not "missing value" then
                        if wIdx is 1 then
                            set activeFlag to "1"
                        else
                            set activeFlag to "0"
                        end if
                        set end of outputRows to ((wIdx as text) & us & activeFlag & us & "window" & us & wLoc & us & wName & us & wName)
                    end if
                end try
                try
                    repeat with p in (every pane of w)
                        try
                            set pLoc to rootURL of p as text
                            if pLoc is not "" and pLoc is not "missing value" then
                                set end of outputRows to ((wIdx as text) & us & "0" & us & "pane" & us & pLoc & us & wName & us & wName)
                            end if
                        end try
                    end repeat
                end try
                try
                    repeat with t in (every tab of w)
                        try
                            set tLoc to rootURL of t as text
                            if tLoc is not "" and tLoc is not "missing value" then
                                set end of outputRows to ((wIdx as text) & us & "0" & us & "tab" & us & tLoc & us & wName & us & wName)
                            end if
                            try
                                repeat with tp in (every pane of t)
                                    try
                                        set tpLoc to rootURL of tp as text
                                        if tpLoc is not "" and tpLoc is not "missing value" then
                                            set end of outputRows to ((wIdx as text) & us & "0" & us & "tab_pane" & us & tpLoc & us & wName & us & wName)
                                        end if
                                    end try
                                end repeat
                            end try
                        end try
                    end repeat
                end try
            end try
        end repeat
    end tell
end timeout
set AppleScript's text item delimiters to rs
set resultText to outputRows as text
set AppleScript's text item delimiters to ""
return resultText
"""#

    /// Minimal fallback AppleScript querying only top-level `every window` (`rootURL` + `name`).
    public static let minimalWindowAppleScriptSource: String = #"""
set rs to character id 30
set us to character id 31
set outputRows to {}
with timeout of 2 seconds
    tell application id "com.asiafu.Bloom"
        set ws to every window
        set wIdx to 0
        repeat with w in ws
            set wIdx to wIdx + 1
            try
                set wName to ""
                try
                    set wName to name of w as text
                    if wName is "missing value" then set wName to ""
                end try
                set wLoc to rootURL of w as text
                if wLoc is not "" and wLoc is not "missing value" then
                    if wIdx is 1 then
                        set activeFlag to "1"
                    else
                        set activeFlag to "0"
                    end if
                    set end of outputRows to ((wIdx as text) & us & activeFlag & us & "window" & us & wLoc & us & wName & us & wName)
                end if
            end try
        end repeat
    end tell
end timeout
set AppleScript's text item delimiters to rs
set resultText to outputRows as text
set AppleScript's text item delimiters to ""
return resultText
"""#
}
