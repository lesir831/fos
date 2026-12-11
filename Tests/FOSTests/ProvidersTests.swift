import AppKit
import CoreServices
import Foundation
import XCTest
@testable import FOS

final class ProvidersTests: XCTestCase {
    // MARK: - Test Doubles

    private struct PermissiveFileSystem: FileSystemChecking {
        let excludedPaths: Set<String>

        init(excludedPaths: Set<String> = []) {
            self.excludedPaths = Set(excludedPaths.map(FolderEntry.normalizePath))
        }

        func isExistingDirectory(atPath path: String) -> Bool {
            !excludedPaths.contains(FolderEntry.normalizePath(path))
        }
    }

    private struct MockApplicationQuery: ApplicationQuerying {
        let installedBundleIDs: Set<String>
        let runningByBundleID: [String: [RunningAppInstance]]

        init(
            installed: Set<String> = [],
            running: [String: [RunningAppInstance]] = [:]
        ) {
            self.installedBundleIDs = installed
            self.runningByBundleID = running
        }

        func isInstalled(bundleIdentifier: String) -> Bool {
            installedBundleIDs.contains(bundleIdentifier)
        }

        func runningInstances(bundleIdentifier: String) -> [RunningAppInstance] {
            runningByBundleID[bundleIdentifier] ?? []
        }
    }

    private final class MockAppleScriptExecutor: AppleScriptExecuting, @unchecked Sendable {
        struct Invocation: Sendable {
            let source: String
            let targetBundleIdentifier: String?
            let timeout: TimeInterval
        }

        private let lock = NSLock()
        private var recorded: [Invocation] = []
        private let handler: @Sendable (String, String?, TimeInterval, Int) throws -> String
        private let permissionStatuses: [String: AutomationPermissionStatus]

        init(
            permissionStatuses: [String: AutomationPermissionStatus] = [:],
            handler: @escaping @Sendable (String, String?, TimeInterval, Int) throws -> String
        ) {
            self.permissionStatuses = permissionStatuses
            self.handler = handler
        }

        var invocations: [Invocation] {
            lock.withLock { recorded }
        }

        func execute(
            source: String,
            targetBundleIdentifier: String?,
            timeout: TimeInterval
        ) async throws -> String {
            let callIndex: Int = lock.withLock {
                let idx = recorded.count
                recorded.append(Invocation(source: source, targetBundleIdentifier: targetBundleIdentifier, timeout: timeout))
                return idx
            }
            return try handler(source, targetBundleIdentifier, timeout, callIndex)
        }

        func automationPermissionStatus(for bundleIdentifier: String) -> AutomationPermissionStatus {
            permissionStatuses[bundleIdentifier] ?? .authorized
        }
    }

    private final class MockAXFolderReader: AXFolderReading, @unchecked Sendable {
        private let lock = NSLock()
        private var recordedPIDs: [pid_t] = []
        private let candidatesByPID: [pid_t: [AXWindowFolderCandidate]]

        init(candidatesByPID: [pid_t: [AXWindowFolderCandidate]] = [:]) {
            self.candidatesByPID = candidatesByPID
        }

        var calledPIDs: [pid_t] {
            lock.withLock { recordedPIDs }
        }

        func readWindowFolders(
            processIdentifier: pid_t,
            mode: AXWindowInspectionMode
        ) -> [AXWindowFolderCandidate] {
            lock.withLock { recordedPIDs.append(processIdentifier) }
            return candidatesByPID[processIdentifier] ?? []
        }
    }

    private final class MockFileManagerProvider: FileManagerProvider, @unchecked Sendable {
        let kind: FileManagerKind
        let isInstalled: Bool
        let isRunning: Bool
        private let delayNanoseconds: UInt64
        private let entries: [FolderEntry]
        private let lock = NSLock()
        private var _fetchCount = 0

        init(
            kind: FileManagerKind,
            isInstalled: Bool = true,
            isRunning: Bool = true,
            delayNanoseconds: UInt64 = 0,
            entries: [FolderEntry] = []
        ) {
            self.kind = kind
            self.isInstalled = isInstalled
            self.isRunning = isRunning
            self.delayNanoseconds = delayNanoseconds
            self.entries = entries
        }

        var fetchCount: Int {
            lock.withLock { _fetchCount }
        }

        func fetchOpenFolders() async -> [FolderEntry] {
            lock.withLock { _fetchCount += 1 }
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            return entries
        }
    }

    private final class ManualClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date

        init(_ initial: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
            self.current = initial
        }

        func now() -> Date {
            lock.withLock { current }
        }

        func advance(by seconds: TimeInterval) {
            lock.withLock { current = current.addingTimeInterval(seconds) }
        }
    }

    // MARK: - FolderPathNormalizer Tests

    func testFolderPathNormalizerHandlesFileURLsPercentEncodingCJKAndPOSIX() {
        let fs = PermissiveFileSystem()
        let home = "/Users/lesir"

        // Standard file:// URL with trailing slash
        let fos = FolderPathNormalizer.resolveLocalDirectoryURL(
            from: "file:///Users/lesir/code/fos/",
            mode: .fileURLOnly,
            fileSystem: fs,
            homeDirectory: home
        )
        XCTAssertEqual(fos.map { FolderEntry.normalizePath($0.path(percentEncoded: false)) }, "/Users/lesir/code/fos")
        XCTAssertEqual(fos?.hasDirectoryPath, true)

        // file://localhost with percent-encoded Chinese & spaces
        let cjk = FolderPathNormalizer.resolveLocalDirectoryURL(
            from: "file://localhost/Users/lesir/%E4%B8%AD%E6%96%87%20%E7%9B%AE%E5%BD%95/",
            mode: .fileURLOnly,
            fileSystem: fs,
            homeDirectory: home
        )
        XCTAssertEqual(cjk.map { FolderEntry.normalizePath($0.path(percentEncoded: false)) }, "/Users/lesir/中文 目录")

        // Percent-encoded # and literal %20 (must NOT double-decode)
        let sharp = FolderPathNormalizer.resolveLocalDirectoryURL(
            from: "file:///Users/lesir/C%23%20Projects/foo%2520bar/",
            mode: .fileURLOnly,
            fileSystem: fs,
            homeDirectory: home
        )
        XCTAssertEqual(sharp.map { FolderEntry.normalizePath($0.path(percentEncoded: false)) }, "/Users/lesir/C# Projects/foo%20bar")

        // Raw POSIX path with special characters (#, ?, spaces, Chinese)
        let posixSpecial = FolderPathNormalizer.resolveLocalDirectoryURL(
            from: "/Users/lesir/C# Projects/测试?目录///",
            mode: .fileURLOrPOSIX,
            fileSystem: fs,
            homeDirectory: home
        )
        XCTAssertEqual(posixSpecial.map { FolderEntry.normalizePath($0.path(percentEncoded: false)) }, "/Users/lesir/C# Projects/测试?目录")

        // Tilde expansion
        let tildeDesktop = FolderPathNormalizer.resolveLocalDirectoryURL(
            from: "~/Desktop/",
            mode: .fileURLOrPOSIX,
            fileSystem: fs,
            homeDirectory: home
        )
        XCTAssertEqual(tildeDesktop.map { FolderEntry.normalizePath($0.path(percentEncoded: false)) }, "/Users/lesir/Desktop")

        let tildeHome = FolderPathNormalizer.resolveLocalDirectoryURL(
            from: "~",
            mode: .fileURLOrPOSIX,
            fileSystem: fs,
            homeDirectory: home
        )
        XCTAssertEqual(tildeHome.map { FolderEntry.normalizePath($0.path(percentEncoded: false)) }, "/Users/lesir")

        // Root directory preserved
        let root = FolderPathNormalizer.resolveLocalDirectoryURL(
            from: "/",
            mode: .fileURLOrPOSIX,
            fileSystem: fs,
            homeDirectory: home
        )
        XCTAssertEqual(root.map { FolderEntry.normalizePath($0.path(percentEncoded: false)) }, "/")

        // Strict fileURLOnly rejects raw POSIX
        XCTAssertNil(
            FolderPathNormalizer.resolveLocalDirectoryURL(
                from: "/Users/lesir/code/fos",
                mode: .fileURLOnly,
                fileSystem: fs,
                homeDirectory: home
            )
        )
    }

    func testFolderPathNormalizerRejectsRemoteSchemesVirtualPathsAndNonDirectories() throws {
        let fs = PermissiveFileSystem()
        let home = "/Users/lesir"

        let rejectedURLs = [
            "ftp://files.example.com/pub",
            "sftp://dev.example.com/home/lesir",
            "smb://nas.local/Media",
            "afp://server.local/Share",
            "qs://recent",
            "qs://workspace/default",
            "http://example.com/folder",
            "https://example.com/folder",
            "file://remote-nas.local/share/docs",
            "missing value",
            "",
            "   ",
            "Recents",
            "AirDrop"
        ]

        for raw in rejectedURLs {
            XCTAssertNil(
                FolderPathNormalizer.resolveLocalDirectoryURL(
                    from: raw,
                    mode: .fileURLOrPOSIX,
                    fileSystem: fs,
                    homeDirectory: home
                ),
                "Expected '\(raw)' to be rejected"
            )
        }

        // Virtual Finder locations rejected when excludeVirtualFinderLocations == true
        let virtualFinderPaths = [
            "/System/Library/CoreServices/Finder.app/Contents/Resources/MyLibraries/myDocuments.cannedSearch",
            "/Users/lesir/Library/Saved Searches/RecentSwift.savedSearch",
            "/Users/lesir/.Trash",
            "/.Trashes/501"
        ]
        for path in virtualFinderPaths {
            XCTAssertNil(
                FolderPathNormalizer.resolveLocalDirectoryURL(
                    from: path,
                    mode: .fileURLOrPOSIX,
                    fileSystem: fs,
                    homeDirectory: home,
                    excludeVirtualFinderLocations: true
                ),
                "Expected virtual Finder path '\(path)' to be skipped"
            )
        }

        // Real filesystem check: existing directory passes, regular file and missing path fail
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("fos-provider-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let tempFile = tempRoot.appendingPathComponent("notes.txt")
        try Data("hello".utf8).write(to: tempFile)
        let missingDir = tempRoot.appendingPathComponent("does-not-exist")

        XCTAssertNotNil(
            FolderPathNormalizer.resolveLocalDirectoryURL(
                from: tempRoot.absoluteString,
                mode: .fileURLOnly,
                fileSystem: SystemFileSystemChecker.shared
            )
        )
        XCTAssertNil(
            FolderPathNormalizer.resolveLocalDirectoryURL(
                from: tempFile.absoluteString,
                mode: .fileURLOnly,
                fileSystem: SystemFileSystemChecker.shared
            )
        )
        XCTAssertNil(
            FolderPathNormalizer.resolveLocalDirectoryURL(
                from: missingDir.absoluteString,
                mode: .fileURLOnly,
                fileSystem: SystemFileSystemChecker.shared
            )
        )
    }

    // MARK: - FinderProvider Parser & Fallback Tests

    func testFinderParserHandlesOrderingEncodingSpecialLocationsAndDedup() {
        let us = ProviderWireFormat.fieldSeparator
        let rs = ProviderWireFormat.recordSeparator
        let fs = PermissiveFileSystem(excludedPaths: ["/Volumes/DisconnectedNAS"])
        let home = "/Users/lesir"

        // Intentionally out-of-order window indices + Recents + Trash + disconnected NAS + duplicate path + CJK
        let output = [
            "3\(us)file:///Users/lesir/%E9%A1%B9%E7%9B%AE/%E6%B5%8B%E8%AF%95%20%E7%9B%AE%E5%BD%95/\(us)测试 目录",
            "1\(us)file:///Users/lesir/code/fos/\(us)fos",
            "2\(us)/Users/lesir/Desktop/\(us)桌面",
            "4\(us)/System/Library/CoreServices/Finder.app/Contents/Resources/MyLibraries/myDocuments.cannedSearch\(us)最近使用",
            "5\(us)/Users/lesir/.Trash\(us)废纸篓",
            "6\(us)/Volumes/DisconnectedNAS\(us)NAS",
            "7\(us)file:///Users/lesir/code/fos/\(us)fos duplicate"
        ].joined(separator: rs)

        let entries = FinderProvider.parseAppleScriptOutput(
            output,
            fileSystem: fs,
            homeDirectory: home
        )

        XCTAssertEqual(entries.map(\.path), [
            "/Users/lesir/code/fos",
            "/Users/lesir/Desktop",
            "/Users/lesir/项目/测试 目录"
        ])
        XCTAssertEqual(entries.map(\.isActive), [true, false, false])
        XCTAssertEqual(entries.map(\.rank), [0, 1, 2])
        XCTAssertEqual(entries.map(\.source), [.finder, .finder, .finder])
        XCTAssertEqual(entries[2].displayName, "测试 目录")
        XCTAssertEqual(entries[1].windowTitle, "桌面")
    }

    func testFinderProviderEnforcesNonRunningGuardAndAXFallback() async {
        // 1. Not running -> never executes AppleScript or AX
        let neverExecutor = MockAppleScriptExecutor { _, _, _, _ in
            XCTFail("AppleScriptExecutor must NOT be called when Finder is not running")
            return ""
        }
        let neverAX = MockAXFolderReader()
        let closedFinder = FinderProvider(
            executor: neverExecutor,
            appQuery: MockApplicationQuery(installed: [FinderProvider.bundleIdentifier], running: [:]),
            axReader: neverAX,
            fileSystem: PermissiveFileSystem()
        )

        XCTAssertTrue(closedFinder.isInstalled)
        XCTAssertFalse(closedFinder.isRunning)
        let closedResults = await closedFinder.fetchOpenFolders()
        XCTAssertTrue(closedResults.isEmpty)
        XCTAssertTrue(neverExecutor.invocations.isEmpty)
        XCTAssertTrue(neverAX.calledPIDs.isEmpty)

        // 2. Running, AppleScript denied (-1743) -> falls back to AXUIElement cleanly
        let deniedExecutor = MockAppleScriptExecutor { _, bundleID, _, _ in
            throw AppleScriptError.permissionDenied(bundleIdentifier: bundleID)
        }
        let axReader = MockAXFolderReader(candidatesByPID: [
            1473: [
                AXWindowFolderCandidate(rawLocation: "file:///Users/lesir/Downloads/", windowTitle: "下载", windowIndex: 1, isActive: true),
                AXWindowFolderCandidate(rawLocation: "file:///Users/lesir/Documents/", windowTitle: "文稿", windowIndex: 2, isActive: false)
            ]
        ])
        let runningQuery = MockApplicationQuery(
            installed: [FinderProvider.bundleIdentifier],
            running: [
                FinderProvider.bundleIdentifier: [
                    RunningAppInstance(bundleIdentifier: FinderProvider.bundleIdentifier, processIdentifier: 1473)
                ]
            ]
        )

        let fallbackFinder = FinderProvider(
            executor: deniedExecutor,
            appQuery: runningQuery,
            axReader: axReader,
            fileSystem: PermissiveFileSystem()
        )
        let fallbackEntries = await fallbackFinder.fetchOpenFolders()
        XCTAssertEqual(fallbackEntries.map(\.path), ["/Users/lesir/Downloads", "/Users/lesir/Documents"])
        XCTAssertEqual(fallbackEntries.map(\.isActive), [true, false])
        XCTAssertEqual(axReader.calledPIDs, [1473])
    }

    // MARK: - QSpaceProvider Parser, Multi-Variant & Fallback Tests

    func testQSpaceParserHandlesMultiPaneMultiTabPriorityAndStrictFileURLFiltering() {
        let us = ProviderWireFormat.fieldSeparator
        let rs = ProviderWireFormat.recordSeparator
        let fs = PermissiveFileSystem(excludedPaths: ["/Users/lesir/code/fos/README.md"])

        let output = [
            // Window 1: tab emitted before active_pane to verify deterministic role ranking + active dedup
            "1\(us)0\(us)pane_tab\(us)file:///Users/lesir/tab-other-pane/\(us)tab-other-pane\(us)Workspace 1",
            "1\(us)0\(us)active_pane_tab\(us)file:///Users/lesir/code/fos/\(us)fos\(us)Workspace 1",
            "1\(us)0\(us)active_pane_tab\(us)file:///Users/lesir/%E4%B8%AD%E6%96%87%20Tab/\(us)中文 Tab\(us)Workspace 1",
            "1\(us)1\(us)active_pane\(us)file:///Users/lesir/code/fos/\(us)fos\(us)Workspace 1",
            "1\(us)0\(us)pane\(us)file:///Users/lesir/Documents/\(us)Documents\(us)Workspace 1",
            // Non-file & invalid URLs must be strictly filtered out
            "1\(us)0\(us)pane\(us)sftp://prod.example.com/var/log\(us)log\(us)Workspace 1",
            "1\(us)0\(us)pane_tab\(us)ftp://ftp.example.com/pub\(us)pub\(us)Workspace 1",
            "1\(us)0\(us)pane_tab\(us)smb://nas.local/backups\(us)backups\(us)Workspace 1",
            "1\(us)0\(us)pane_tab\(us)qs://recent\(us)Recents\(us)Workspace 1",
            "1\(us)0\(us)pane_tab\(us)file:///Users/lesir/code/fos/README.md\(us)README.md\(us)Workspace 1",
            "1\(us)0\(us)pane_tab\(us)/Users/lesir/raw-posix-rejected\(us)raw\(us)Workspace 1",
            // Window 2: active pane is NOT globally active (activeFlag == 0)
            "2\(us)0\(us)active_pane\(us)file:///Users/lesir/Downloads/\(us)Downloads\(us)Workspace 2",
            "2\(us)0\(us)pane_tab\(us)file:///Users/lesir/Desktop/\(us)Desktop\(us)Workspace 2"
        ].joined(separator: rs)

        let entries = QSpaceProvider.parseAppleScriptOutput(
            output,
            bundleIdentifier: QSpaceProvider.proBundleIdentifier,
            fileSystem: fs
        )

        XCTAssertEqual(entries.map(\.path), [
            "/Users/lesir/code/fos",
            "/Users/lesir/Documents",
            "/Users/lesir/中文 Tab",
            "/Users/lesir/tab-other-pane",
            "/Users/lesir/Downloads",
            "/Users/lesir/Desktop"
        ])
        XCTAssertEqual(entries.map(\.isActive), [true, false, false, false, false, false])
        XCTAssertEqual(entries.map(\.rank), [0, 1, 2, 3, 4, 5])
        XCTAssertEqual(entries.first?.sourceBundleID, QSpaceProvider.proBundleIdentifier)
        XCTAssertEqual(entries[2].displayName, "中文 Tab")
    }

    func testQSpaceProviderQueriesBothRunningVariantsAndFallsBackToAX() async {
        let us = ProviderWireFormat.fieldSeparator
        let proID = QSpaceProvider.proBundleIdentifier
        let stdID = QSpaceProvider.standardBundleIdentifier

        let appQuery = MockApplicationQuery(
            installed: [proID, stdID],
            running: [
                proID: [RunningAppInstance(bundleIdentifier: proID, processIdentifier: 5001)],
                stdID: [RunningAppInstance(bundleIdentifier: stdID, processIdentifier: 5002)]
            ]
        )

        // Pro succeeds via AppleScript; Standard gets -1744 and falls back to AX
        let executor = MockAppleScriptExecutor { _, bundleID, _, _ in
            if bundleID == proID {
                return "1\(us)1\(us)active_pane\(us)file:///Users/lesir/ProFolder/\(us)ProFolder\(us)Pro"
            }
            throw AppleScriptError.requiresUserConsent(bundleIdentifier: bundleID)
        }
        let axReader = MockAXFolderReader(candidatesByPID: [
            5002: [
                AXWindowFolderCandidate(rawLocation: "/Users/lesir/ProFolder", windowTitle: "Dup", windowIndex: 1, isActive: false),
                AXWindowFolderCandidate(rawLocation: "/Users/lesir/StdFolder", windowTitle: "Std", windowIndex: 2, isActive: false)
            ]
        ])

        let provider = QSpaceProvider(
            executor: executor,
            appQuery: appQuery,
            axReader: axReader,
            fileSystem: PermissiveFileSystem()
        )

        XCTAssertTrue(provider.isInstalled)
        XCTAssertTrue(provider.isRunning)
        XCTAssertEqual(provider.runningBundleIdentifiers, [proID, stdID])

        let entries = await provider.fetchOpenFolders()
        XCTAssertEqual(entries.map(\.path), ["/Users/lesir/ProFolder", "/Users/lesir/StdFolder"])
        XCTAssertEqual(entries[0].sourceBundleID, proID)
        XCTAssertTrue(entries[0].isActive)
        XCTAssertEqual(entries[1].sourceBundleID, stdID)
        XCTAssertEqual(axReader.calledPIDs, [5002])
    }

    // MARK: - BloomProvider Parser, Compile Fallback & AX Fallback Tests

    func testBloomParserNormalizesFileURLsAndRawPOSIXPathsInPriorityOrder() {
        let us = ProviderWireFormat.fieldSeparator
        let rs = ProviderWireFormat.recordSeparator
        let fs = PermissiveFileSystem(excludedPaths: ["/Users/lesir/missing-file.txt"])
        let home = "/Users/lesir"

        let output = [
            "1\(us)1\(us)window\(us)file:///Users/lesir/code/fos/\(us)fos\(us)fos",
            "1\(us)0\(us)pane\(us)/Users/lesir/项目/Bloom 目录/\(us)Bloom 目录\(us)fos",
            "1\(us)0\(us)tab\(us)~/Documents\(us)Documents\(us)fos",
            "1\(us)0\(us)tab_pane\(us)file:///Users/lesir/code/fos/\(us)fos\(us)fos",
            "1\(us)0\(us)tab_pane\(us)sftp://remote/path\(us)remote\(us)fos",
            "1\(us)0\(us)tab_pane\(us)/Users/lesir/missing-file.txt\(us)missing\(us)fos",
            "2\(us)0\(us)window\(us)/Users/lesir/Downloads\(us)Downloads\(us)Downloads"
        ].joined(separator: rs)

        let entries = BloomProvider.parseAppleScriptOutput(
            output,
            fileSystem: fs,
            homeDirectory: home
        )

        XCTAssertEqual(entries.map(\.path), [
            "/Users/lesir/code/fos",
            "/Users/lesir/项目/Bloom 目录",
            "/Users/lesir/Documents",
            "/Users/lesir/Downloads"
        ])
        XCTAssertEqual(entries.map(\.isActive), [true, false, false, false])
        XCTAssertEqual(entries.map(\.source), [.bloom, .bloom, .bloom, .bloom])
        XCTAssertEqual(entries[0].sourceBundleID, BloomProvider.bundleIdentifier)
    }

    func testBloomProviderRetriesOnOlderSDEFCompileErrorAndRespectsRunningGuard() async {
        let us = ProviderWireFormat.fieldSeparator
        let bloomID = BloomProvider.bundleIdentifier

        // 1. Not running -> zero invocations
        let unusedExecutor = MockAppleScriptExecutor { _, _, _, _ in
            XCTFail("Bloom must not execute AppleScript when not running")
            return ""
        }
        let closedBloom = BloomProvider(
            executor: unusedExecutor,
            appQuery: MockApplicationQuery(installed: [], running: [:]),
            fileSystem: PermissiveFileSystem()
        )
        XCTAssertFalse(closedBloom.isInstalled)
        XCTAssertFalse(closedBloom.isRunning)
        let empty = await closedBloom.fetchOpenFolders()
        XCTAssertTrue(empty.isEmpty)

        // 2. Running: first script fails compile (-2741 because older Bloom lacks rootPath),
        //    second script (rootURLOnly) succeeds.
        let retryExecutor = MockAppleScriptExecutor { _, _, _, callIndex in
            if callIndex == 0 {
                throw AppleScriptError.compilationFailed(code: -2741, message: "Expected end of line but found identifier.")
            }
            return "1\(us)1\(us)window\(us)file:///Users/lesir/BloomLegacy/\(us)BloomLegacy\(us)BloomLegacy"
        }
        let runningQuery = MockApplicationQuery(
            installed: [bloomID],
            running: [bloomID: [RunningAppInstance(bundleIdentifier: bloomID, processIdentifier: 7777)]]
        )
        let bloom = BloomProvider(
            executor: retryExecutor,
            appQuery: runningQuery,
            axReader: MockAXFolderReader(),
            fileSystem: PermissiveFileSystem()
        )

        let entries = await bloom.fetchOpenFolders()
        XCTAssertEqual(entries.map(\.path), ["/Users/lesir/BloomLegacy"])
        XCTAssertEqual(retryExecutor.invocations.count, 2)

        // 3. Automation TCC denied (-1743) -> falls back to AXUIElement (document + path/title text starting with / or ~)
        let deniedExecutor = MockAppleScriptExecutor { _, bundleID, _, _ in
            throw AppleScriptError.permissionDenied(bundleIdentifier: bundleID)
        }
        let bloomAX = MockAXFolderReader(candidatesByPID: [
            7777: [
                AXWindowFolderCandidate(rawLocation: "file:///Users/lesir/code/fos/", windowTitle: "fos", windowIndex: 1, isActive: true),
                AXWindowFolderCandidate(rawLocation: "~/Desktop", windowTitle: "~/Desktop", windowIndex: 2, isActive: false),
                AXWindowFolderCandidate(rawLocation: "/Users/lesir/项目/BloomAX", windowTitle: "/Users/lesir/项目/BloomAX", windowIndex: 3, isActive: false)
            ]
        ])
        let axFallbackBloom = BloomProvider(
            executor: deniedExecutor,
            appQuery: runningQuery,
            axReader: bloomAX,
            fileSystem: PermissiveFileSystem()
        )
        let axEntries = await axFallbackBloom.fetchOpenFolders()
        XCTAssertEqual(axEntries.count, 3)
        XCTAssertEqual(axEntries[0].path, "/Users/lesir/code/fos")
        XCTAssertTrue(axEntries[0].isActive)
        XCTAssertEqual(axEntries[1].path, FolderEntry.normalizePath(NSHomeDirectory() + "/Desktop"))
        XCTAssertEqual(axEntries[2].path, "/Users/lesir/项目/BloomAX")
        XCTAssertEqual(bloomAX.calledPIDs, [7777])
    }

    func testQSpaceProviderNonRunningGuardNeverInvokesExecutor() async {
        let executor = MockAppleScriptExecutor { _, _, _, _ in
            XCTFail("QSpace must NOT invoke AppleScript when neither variant is running")
            return ""
        }
        let qspace = QSpaceProvider(
            executor: executor,
            appQuery: MockApplicationQuery(installed: [QSpaceProvider.proBundleIdentifier], running: [:]),
            axReader: MockAXFolderReader(),
            fileSystem: PermissiveFileSystem()
        )
        XCTAssertTrue(qspace.isInstalled)
        XCTAssertFalse(qspace.isRunning)
        XCTAssertTrue(qspace.runningBundleIdentifiers.isEmpty)
        let entries = await qspace.fetchOpenFolders()
        XCTAssertTrue(entries.isEmpty)
        XCTAssertTrue(executor.invocations.isEmpty)
    }

    // MARK: - AppleScriptExecutor Unit Tests (Zero TCC Prompts)

    func testAppleScriptExecutorRunsLocalScriptEnforcesRunningGuardTimeoutAndErrorMapping() async throws {
        // Error code mapping
        XCTAssertEqual(
            AppleScriptError.from(errorNumber: -1743, message: "Denied", bundleIdentifier: "com.apple.finder", timeout: 1.8),
            .permissionDenied(bundleIdentifier: "com.apple.finder")
        )
        XCTAssertEqual(
            AppleScriptError.from(errorNumber: -1744, message: "Consent", bundleIdentifier: "com.apple.finder", timeout: 1.8),
            .requiresUserConsent(bundleIdentifier: "com.apple.finder")
        )
        XCTAssertEqual(
            AppleScriptError.from(errorNumber: -1712, message: "Timeout", bundleIdentifier: "com.apple.finder", timeout: 1.8),
            .timedOut(bundleIdentifier: "com.apple.finder", timeout: 1.8)
        )
        XCTAssertEqual(
            AppleScriptError.from(errorNumber: -600, message: "Not running", bundleIdentifier: "com.asiafu.Bloom", timeout: 1.8),
            .applicationNotRunning(bundleIdentifier: "com.asiafu.Bloom")
        )
        XCTAssertTrue(AppleScriptError.permissionDenied(bundleIdentifier: nil).shouldFallbackToAccessibility)
        XCTAssertTrue(AppleScriptError.requiresUserConsent(bundleIdentifier: nil).shouldFallbackToAccessibility)
        XCTAssertFalse(AppleScriptError.applicationNotRunning(bundleIdentifier: "x").shouldFallbackToAccessibility)

        // Locale-independent osascript stderr parsing (including zh_CN localized syntax error messages)
        XCTAssertEqual(
            AppleScriptExecutor.parseStderrError(
                "6:43: execution error: Not authorized to send Apple events (-1743)\n",
                bundleIdentifier: "com.apple.finder"
            ),
            .permissionDenied(bundleIdentifier: "com.apple.finder")
        )
        XCTAssertEqual(
            AppleScriptExecutor.parseStderrError(
                "6:29: execution error: User consent required (-1744)\n",
                bundleIdentifier: "com.jinghaoshe.qspace.pro"
            ),
            .requiresUserConsent(bundleIdentifier: "com.jinghaoshe.qspace.pro")
        )
        XCTAssertEqual(
            AppleScriptExecutor.parseStderrError(
                "6:28: execution error: AppleEvent timed out (-1712)\n",
                bundleIdentifier: "com.apple.finder",
                timeout: 1.8
            ),
            .timedOut(bundleIdentifier: "com.apple.finder", timeout: 1.8)
        )
        if case let .compilationFailed(code, _) = AppleScriptExecutor.parseStderrError(
            "33:33: syntax error: 预期是“,”，却找到脚本的结尾。 (-2741)\n",
            bundleIdentifier: "com.asiafu.Bloom"
        ) {
            XCTAssertEqual(code, -2741)
        } else {
            XCTFail("Expected zh_CN syntax error to parse as .compilationFailed(-2741)")
        }

        let executor = AppleScriptExecutor(
            appQuery: MockApplicationQuery(installed: [], running: [:]),
            consentPolicy: .neverPrompt
        )

        // Pure local script (no external app target) executes off-main-thread cleanly
        let result = try await executor.execute(
            source: "return \"fos-中文-ok\"",
            targetBundleIdentifier: nil,
            timeout: 1.8
        )
        XCTAssertEqual(result, "fos-中文-ok")

        // Syntax error surfaces as .compilationFailed via compileAndReturnError
        do {
            _ = try await executor.execute(
                source: "this is not valid ((( applescript",
                targetBundleIdentifier: nil,
                timeout: 1.8
            )
            XCTFail("Expected compilationFailed error")
        } catch let error as AppleScriptError {
            guard case .compilationFailed = error else {
                XCTFail("Expected .compilationFailed, got \(error)")
                return
            }
        }

        // Critical non-running guard throws immediately before invoking AppleEvents
        do {
            _ = try await executor.execute(
                source: "return \"should-not-run\"",
                targetBundleIdentifier: "com.nonexistent.fos.closedapp",
                timeout: 1.8
            )
            XCTFail("Expected applicationNotRunning error")
        } catch let error as AppleScriptError {
            XCTAssertEqual(error, .applicationNotRunning(bundleIdentifier: "com.nonexistent.fos.closedapp"))
        }

        // Timeout enforcement
        do {
            _ = try await executor.execute(
                source: "delay 1.0\nreturn \"late\"",
                targetBundleIdentifier: nil,
                timeout: 0.15
            )
            XCTFail("Expected timedOut error")
        } catch let error as AppleScriptError {
            guard case .timedOut = error else {
                XCTFail("Expected .timedOut, got \(error)")
                return
            }
        }

        // Concurrent Swift Tasks serialize safely on the dedicated background queue
        let freshExecutor = AppleScriptExecutor(
            appQuery: MockApplicationQuery(),
            consentPolicy: .neverPrompt
        )
        let concurrentResults = try await withThrowingTaskGroup(of: (Int, String).self) { group in
            for idx in 0..<6 {
                group.addTask {
                    let out = try await freshExecutor.execute(
                        source: "return \"item-\(idx)\"",
                        targetBundleIdentifier: nil,
                        timeout: 2.0
                    )
                    return (idx, out)
                }
            }
            var map: [Int: String] = [:]
            for try await (idx, out) in group {
                map[idx] = out
            }
            return map
        }
        for idx in 0..<6 {
            XCTAssertEqual(concurrentResults[idx], "item-\(idx)")
        }
    }

    // MARK: - ProviderAggregator Tests

    func testProviderAggregatorConcurrencyRankingDeduplicationFavoritesRecentsAndCache() async {
        let finder = MockFileManagerProvider(
            kind: .finder,
            isInstalled: true,
            isRunning: true,
            delayNanoseconds: 35_000_000, // slower than QSpace to verify deterministic order
            entries: [
                FolderEntry(url: URL(fileURLWithPath: "/Users/lesir/code/fos"), source: .finder, isActive: true, rank: 0),
                FolderEntry(url: URL(fileURLWithPath: "/Users/lesir/Downloads"), source: .finder, isActive: false, rank: 1),
                FolderEntry(url: URL(fileURLWithPath: "/Users/lesir/SharedDoc"), source: .finder, isActive: false, rank: 2)
            ]
        )

        let bloom = MockFileManagerProvider(
            kind: .bloom,
            isInstalled: true,
            isRunning: false, // NOT running -> must never be called!
            entries: [
                FolderEntry(url: URL(fileURLWithPath: "/Users/lesir/ShouldNotAppear"), source: .bloom, isActive: true, rank: 0)
            ]
        )

        let qspace = MockFileManagerProvider(
            kind: .qspace,
            isInstalled: true,
            isRunning: true,
            delayNanoseconds: 5_000_000, // finishes before Finder
            entries: [
                // Active in QSpace AND inactive in Finder -> QSpace active should rank above inactive Finder
                FolderEntry(url: URL(fileURLWithPath: "/Users/lesir/SharedDoc"), source: .qspace, isActive: true, rank: 0),
                // Duplicate of Finder active -> merges into Finder as secondary source
                FolderEntry(url: URL(fileURLWithPath: "/Users/lesir/code/fos"), source: .qspace, isActive: false, rank: 1),
                FolderEntry(url: URL(fileURLWithPath: "/Users/lesir/Projects"), source: .qspace, isActive: false, rank: 2)
            ]
        )

        let clock = ManualClock()
        let aggregator = ProviderAggregator(
            providers: [finder, bloom, qspace],
            cacheTTL: 0.4,
            now: { clock.now() }
        )

        let favorites = [
            URL(fileURLWithPath: "/Users/lesir/code/fos/"), // overlaps Finder + QSpace
            URL(fileURLWithPath: "/Users/lesir/FavoritesOnly")
        ]
        let recents = [
            URL(fileURLWithPath: "/Users/lesir/FavoritesOnly/"), // overlaps Favorite
            URL(fileURLWithPath: "/Users/lesir/RecentOnly")
        ]

        let entries = await aggregator.fetchAllFolders(
            enabledKinds: FileManagerKind.defaultEnabled,
            favorites: favorites,
            recents: recents
        )

        // Bloom was not running -> never fetched!
        XCTAssertEqual(bloom.fetchCount, 0)
        XCTAssertEqual(finder.fetchCount, 1)
        XCTAssertEqual(qspace.fetchCount, 1)

        // Expected order:
        // 0. /Users/lesir/code/fos   (Finder active, secondary: [QSpace, Favorite])
        // 1. /Users/lesir/SharedDoc  (QSpace active, secondary: [Finder])
        // 2. /Users/lesir/Downloads  (Finder inactive)
        // 3. /Users/lesir/Projects   (QSpace inactive)
        // 4. /Users/lesir/FavoritesOnly (Favorite, secondary: [Recent])
        // 5. /Users/lesir/RecentOnly    (Recent)
        XCTAssertEqual(entries.map(\.path), [
            "/Users/lesir/code/fos",
            "/Users/lesir/SharedDoc",
            "/Users/lesir/Downloads",
            "/Users/lesir/Projects",
            "/Users/lesir/FavoritesOnly",
            "/Users/lesir/RecentOnly"
        ])

        XCTAssertEqual(entries[0].source, .finder)
        XCTAssertTrue(entries[0].isActive)
        XCTAssertEqual(entries[0].secondarySources, [.qspace, .favorite])

        XCTAssertEqual(entries[1].source, .qspace)
        XCTAssertTrue(entries[1].isActive)
        XCTAssertEqual(entries[1].secondarySources, [.finder])

        XCTAssertEqual(entries[4].source, .favorite)
        XCTAssertEqual(entries[4].secondarySources, [.recent])
        XCTAssertGreaterThan(entries[4].rank, entries[3].rank)

        XCTAssertEqual(entries[5].source, .recent)
        XCTAssertGreaterThan(entries[5].rank, entries[4].rank)

        // Verify alignment with FuzzyMatcher defaultOrder (empty query preserves exact aggregated order)
        let matcherScored = FuzzyMatcher().filter(entries, query: "")
        XCTAssertEqual(matcherScored.map(\.entry.path), entries.map(\.path))

        // Provider statuses summary for Menu Bar / Preferences UI
        let statuses = aggregator.providerStatuses(enabledKinds: FileManagerKind.defaultEnabled)
        XCTAssertEqual(statuses.count, 3)
        XCTAssertEqual(statuses[0], ProviderStatusSummary(kind: .finder, isInstalled: true, isRunning: true, isEnabled: true, openFolderCount: 3))
        XCTAssertEqual(statuses[1], ProviderStatusSummary(kind: .bloom, isInstalled: true, isRunning: false, isEnabled: true, openFolderCount: 0))
        XCTAssertEqual(statuses[2], ProviderStatusSummary(kind: .qspace, isInstalled: true, isRunning: true, isEnabled: true, openFolderCount: 3))

        // Short-TTL cache hit within 400ms
        clock.advance(by: 0.2)
        _ = await aggregator.fetchAllFolders(
            enabledKinds: FileManagerKind.defaultEnabled,
            favorites: favorites,
            recents: recents
        )
        XCTAssertEqual(finder.fetchCount, 1)
        XCTAssertEqual(qspace.fetchCount, 1)

        // Changing enabledKinds immediately bypasses cache and filters out QSpace + Recents
        let finderOnly = await aggregator.fetchAllFolders(
            enabledKinds: [.finder, .favorite],
            favorites: favorites,
            recents: recents
        )
        XCTAssertEqual(finder.fetchCount, 2)
        XCTAssertEqual(qspace.fetchCount, 1)
        XCTAssertFalse(finderOnly.contains(where: { $0.source == .qspace || $0.source == .recent }))
        XCTAssertTrue(finderOnly.contains(where: { $0.source == .favorite }))

        // Advancing clock past 400ms expires cache
        clock.advance(by: 0.5)
        _ = await aggregator.fetchAllFolders(
            enabledKinds: [.finder, .favorite],
            favorites: favorites,
            recents: recents
        )
        XCTAssertEqual(finder.fetchCount, 3)

        // Manual refreshAllFolders bypasses valid cache immediately
        _ = await aggregator.refreshAllFolders(
            enabledKinds: [.finder, .favorite],
            favorites: favorites,
            recents: recents
        )
        XCTAssertEqual(finder.fetchCount, 4)

        // invalidateCache() clears cached snapshot so next fetchAllFolders queries live
        aggregator.invalidateCache()
        _ = await aggregator.fetchAllFolders(
            enabledKinds: [.finder, .favorite],
            favorites: favorites,
            recents: recents
        )
        XCTAssertEqual(finder.fetchCount, 5)
    }

    // MARK: - Live Non-Intrusive Environment Smoke Test (Zero TCC Prompts)

    func testLiveProvidersDiscoveryAndNonPromptingFetchSmokeTest() async {
        let silentExecutor = AppleScriptExecutor(consentPolicy: .neverPrompt)
        let finder = FinderProvider(executor: silentExecutor)
        let bloom = BloomProvider(executor: silentExecutor)
        let qspace = QSpaceProvider(executor: silentExecutor)

        // Finder is always installed on macOS
        XCTAssertTrue(finder.isInstalled)

        // Non-prompting aggregator fetch must complete quickly without triggering TCC modals
        let aggregator = ProviderAggregator(providers: [finder, bloom, qspace])
        let liveEntries = await aggregator.fetchAllFolders(
            enabledKinds: [.finder, .bloom, .qspace],
            favorites: [],
            recents: []
        )

        // Every returned live folder must be a valid normalized existing directory
        for entry in liveEntries {
            XCTAssertTrue(entry.url.isFileURL)
            XCTAssertTrue(SystemFileSystemChecker.shared.isExistingDirectory(atPath: entry.path))
        }

        let statuses = aggregator.providerStatuses()
        XCTAssertEqual(statuses.map(\.kind), [.finder, .bloom, .qspace])
        XCTAssertTrue(statuses[0].isInstalled)
        XCTAssertEqual(SystemAXFolderReader.messagingTimeoutSeconds, 0.25)
    }

    // MARK: - TCC Consent Deadlock Prevention & Screen-Lock Regression Tests

    func testAppleScriptExecutorSkipsConsentPromptWhenScreenIsLocked() async {
        final class ProbeRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var calls: [(String, Bool)] = []
            func record(_ bundleID: String, _ ask: Bool) {
                lock.withLock { calls.append((bundleID, ask)) }
            }
            var snapshot: [(String, Bool)] { lock.withLock { calls } }
        }

        let recorder = ProbeRecorder()
        let finderID = FinderProvider.bundleIdentifier
        let runningQuery = MockApplicationQuery(
            installed: [finderID],
            running: [finderID: [RunningAppInstance(bundleIdentifier: finderID, processIdentifier: 1473)]]
        )

        let executor = AppleScriptExecutor(
            appQuery: runningQuery,
            consentPolicy: .promptOnceInAppBundle(cooldownSeconds: 60),
            permissionCheckTimeout: 0.3,
            screenLockChecker: { true },
            isAppBundleChecker: { true },
            permissionProbe: { bundleID, ask in
                recorder.record(bundleID, ask)
                return OSStatus(errAEEventWouldRequireUserConsent) // -1744
            }
        )

        do {
            _ = try await executor.execute(source: "return \"ok\"", targetBundleIdentifier: finderID, timeout: 1.0)
            XCTFail("Expected requiresUserConsent")
        } catch let error as AppleScriptError {
            XCTAssertEqual(error, .requiresUserConsent(bundleIdentifier: finderID))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // Explicit requestAutomationPermission must also skip prompting while screen is locked
        let explicitStatus = await executor.requestAutomationPermission(for: finderID)
        XCTAssertEqual(explicitStatus, .requiresUserConsent)

        // Yield briefly to confirm no background consent task ran with askUserIfNeeded == true
        try? await Task.sleep(nanoseconds: 50_000_000)
        let asks = recorder.snapshot.filter { $0.1 == true }
        XCTAssertTrue(asks.isEmpty, "Must never invoke askUserIfNeeded=true while screen is locked")
    }

    func testAppleScriptExecutorShortCircuitsWhileConsentInFlightAndNeverDeadlocksAggregator() async {
        let finderID = FinderProvider.bundleIdentifier
        let qspaceID = QSpaceProvider.proBundleIdentifier

        let runningQuery = MockApplicationQuery(
            installed: [finderID, qspaceID],
            running: [
                finderID: [RunningAppInstance(bundleIdentifier: finderID, processIdentifier: 1473)],
                qspaceID: [RunningAppInstance(bundleIdentifier: qspaceID, processIdentifier: 53786)]
            ]
        )

        final class ConsentCoordinator: @unchecked Sendable {
            let promptStarted = DispatchSemaphore(value: 0)
            let releasePrompt = DispatchSemaphore(value: 0)
            private let lock = NSLock()
            private var _nonInteractiveProbesAfterStart = 0
            private var _promptStartedFlag = false
            private var _interactivePrompts = 0
            private var _granted = false

            func handleProbe(_ bundleID: String, ask: Bool) -> OSStatus {
                if ask {
                    lock.withLock {
                        _interactivePrompts += 1
                        _promptStartedFlag = true
                    }
                    promptStarted.signal()
                    _ = releasePrompt.wait(timeout: .now() + 5.0)
                    lock.withLock { _granted = true }
                    return noErr
                } else {
                    let (started, granted) = lock.withLock { (_promptStartedFlag, _granted) }
                    if granted {
                        return noErr
                    }
                    if started {
                        lock.withLock { _nonInteractiveProbesAfterStart += 1 }
                    }
                    return OSStatus(errAEEventWouldRequireUserConsent) // -1744
                }
            }

            var interactivePrompts: Int { lock.withLock { _interactivePrompts } }
            var nonInteractiveProbesAfterStart: Int { lock.withLock { _nonInteractiveProbesAfterStart } }
        }

        let coordinator = ConsentCoordinator()
        let executor = AppleScriptExecutor(
            appQuery: runningQuery,
            consentPolicy: .promptOnceInAppBundle(cooldownSeconds: 60),
            permissionCheckTimeout: 0.3,
            screenLockChecker: { false },
            isAppBundleChecker: { true },
            permissionProbe: { bundleID, ask in
                coordinator.handleProbe(bundleID, ask: ask)
            }
        )

        // Trigger initial -1744 on Finder which kicks off one background consent prompt
        do {
            _ = try await executor.execute(source: "return \"ok\"", targetBundleIdentifier: finderID, timeout: 1.0)
            XCTFail("Expected requiresUserConsent")
        } catch let error as AppleScriptError {
            XCTAssertEqual(error, .requiresUserConsent(bundleIdentifier: finderID))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        // Wait until background consent prompt is actively in flight
        XCTAssertEqual(coordinator.promptStarted.wait(timeout: .now() + 2.0), .success)

        // While consent alert is pending, ProviderAggregator must NOT block in tccd and must
        // immediately return AX fallback folders + Favorites!
        let axReader = MockAXFolderReader(candidatesByPID: [
            1473: [AXWindowFolderCandidate(rawLocation: "file:///Users/lesir/FinderAX/", windowTitle: "FinderAX", windowIndex: 1, isActive: true)],
            53786: [AXWindowFolderCandidate(rawLocation: "file:///Users/lesir/QSpaceAX/", windowTitle: "QSpaceAX", windowIndex: 1, isActive: true)]
        ])
        let finder = FinderProvider(executor: executor, appQuery: runningQuery, axReader: axReader, fileSystem: PermissiveFileSystem())
        let qspace = QSpaceProvider(executor: executor, appQuery: runningQuery, axReader: axReader, fileSystem: PermissiveFileSystem())
        let aggregator = ProviderAggregator(providers: [finder, qspace], cacheTTL: 0)

        let t0 = Date()
        let results = await aggregator.fetchAllFolders(
            enabledKinds: [.finder, .qspace, .favorite],
            favorites: [URL(fileURLWithPath: "/Users/lesir/FavFolder")],
            recents: []
        )
        let elapsed = Date().timeIntervalSince(t0)

        XCTAssertLessThan(elapsed, 0.25, "Aggregator must short-circuit immediately while TCC consent is in flight")
        XCTAssertEqual(results.map(\.path), ["/Users/lesir/FinderAX", "/Users/lesir/QSpaceAX", "/Users/lesir/FavFolder"])
        XCTAssertEqual(coordinator.interactivePrompts, 1, "Must never stack concurrent consent prompts")
        XCTAssertEqual(coordinator.nonInteractiveProbesAfterStart, 0, "Must short-circuit without calling tccd while consent is in flight")

        // Release consent prompt with user granting permission (noErr)
        coordinator.releasePrompt.signal()
        try? await Task.sleep(nanoseconds: 50_000_000)

        // After user grants permission, unresolved cooldown is cleared and status immediately resolves to .authorized
        XCTAssertEqual(executor.automationPermissionStatus(for: finderID), .authorized)
    }

    func testAppleScriptExecutorBoundsHangingPermissionProbeAndFallsBackToAX() async {
        let finderID = FinderProvider.bundleIdentifier
        let runningQuery = MockApplicationQuery(
            installed: [finderID],
            running: [finderID: [RunningAppInstance(bundleIdentifier: finderID, processIdentifier: 1473)]]
        )

        let releaseHungProbe = DispatchSemaphore(value: 0)
        defer { releaseHungProbe.signal() }

        final class InteractiveCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var _count = 0
            func increment() { lock.withLock { _count += 1 } }
            var count: Int { lock.withLock { _count } }
        }
        let interactiveCounter = InteractiveCounter()

        // Simulate tccd blocking AEDeterminePermissionToAutomateTarget(..., false) indefinitely
        let executor = AppleScriptExecutor(
            appQuery: runningQuery,
            consentPolicy: .promptOnceInAppBundle(cooldownSeconds: 60),
            permissionCheckTimeout: 0.15,
            screenLockChecker: { false },
            isAppBundleChecker: { true },
            permissionProbe: { _, ask in
                if ask {
                    interactiveCounter.increment()
                    return OSStatus(errAEEventWouldRequireUserConsent)
                }
                _ = releaseHungProbe.wait(timeout: .now() + 2.0)
                return OSStatus(errAEEventWouldRequireUserConsent)
            }
        )

        let axReader = MockAXFolderReader(candidatesByPID: [
            1473: [AXWindowFolderCandidate(rawLocation: "file:///Users/lesir/RecoveredViaAX/", windowTitle: "Recovered", windowIndex: 1, isActive: true)]
        ])
        let finder = FinderProvider(executor: executor, appQuery: runningQuery, axReader: axReader, fileSystem: PermissiveFileSystem())
        let aggregator = ProviderAggregator(providers: [finder], cacheTTL: 0)

        let t0 = Date()
        let entries = await aggregator.fetchAllFolders(
            enabledKinds: [.finder, .favorite],
            favorites: [URL(fileURLWithPath: "/Users/lesir/FavFallback")],
            recents: []
        )
        let elapsed = Date().timeIntervalSince(t0)

        XCTAssertLessThan(elapsed, 0.5, "Hanging tccd preflight must be bounded by permissionCheckTimeout")
        XCTAssertEqual(entries.map(\.path), ["/Users/lesir/RecoveredViaAX", "/Users/lesir/FavFallback"])
        XCTAssertEqual(interactiveCounter.count, 0, "Timed-out preflight must not trigger an extra consent alert")
    }

    // MARK: - Regression Tests for Finder AppleScript, AX Proxy/PathBar, TCC Cooldown & In-Process Fallback

    func testFinderAppleScriptCompilesWithoutHyphenatedClassBugAndEvaluatesTargetClasses() throws {
        // 1. Compile FinderProvider.appleScriptSource with osacompile & decompile with osadecompile.
        //    Verifies `«class ctrs»`, `«class ccmp»`, `«class cdsk»` compile cleanly to Finder SDEF
        //    class tokens (never `trash - object` / `system attribute -object` / `desktop - object`).
        let tempScpt = FileManager.default.temporaryDirectory
            .appendingPathComponent("fos-finder-script-\(UUID().uuidString).scpt")
        defer { try? FileManager.default.removeItem(at: tempScpt) }

        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/osacompile")
        compile.arguments = ["-o", tempScpt.path, "-"]
        let compileIn = Pipe()
        let compileErr = Pipe()
        compile.standardInput = compileIn
        compile.standardError = compileErr
        try compile.run()
        try compileIn.fileHandleForWriting.write(contentsOf: Data(FinderProvider.appleScriptSource.utf8))
        try compileIn.fileHandleForWriting.close()
        compile.waitUntilExit()

        let compileStderr = String(data: compileErr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(compile.terminationStatus, 0, "Finder AppleScript must compile cleanly: \(compileStderr)")

        let decompile = Process()
        decompile.executableURL = URL(fileURLWithPath: "/usr/bin/osadecompile")
        decompile.arguments = [tempScpt.path]
        let decompileOut = Pipe()
        decompile.standardOutput = decompileOut
        try decompile.run()
        let decompiled = String(data: decompileOut.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        decompile.waitUntilExit()

        XCTAssertEqual(decompile.terminationStatus, 0)
        XCTAssertTrue(decompiled.contains("trash-object"), "Decompiled script must reference Finder trash-object class")
        XCTAssertTrue(decompiled.contains("computer-object"), "Decompiled script must reference Finder computer-object class")
        XCTAssertTrue(decompiled.contains("desktop-object"), "Decompiled script must reference Finder desktop-object class")
        XCTAssertFalse(decompiled.contains("trash - object"), "Must never compile trash-object as subtraction")
        XCTAssertFalse(decompiled.contains("desktop - object"), "Must never compile desktop-object as subtraction")
        XCTAssertFalse(decompiled.contains("system attribute"), "Must never compile computer-object as system attribute subtraction")

        // 2. Execute class-matching logic under `using terms from application id "com.apple.finder"`
        //    (zero AppleEvents sent to Finder, zero TCC prompts) to verify no runtime -2753 error occurs.
        let evalScript = """
        using terms from application id "com.apple.finder"
            set results to {}
            repeat with itemRef in {folder, disk, «class cdsk», «class ctrs», «class ccmp»}
                set tClass to contents of itemRef
                if tClass is «class ctrs» or tClass is «class ccmp» then
                    set end of results to "SKIP"
                else if tClass is «class cdsk» then
                    set end of results to "DESKTOP"
                else
                    set end of results to "NORMAL"
                end if
            end repeat
            set AppleScript's text item delimiters to ","
            return results as text
        end using terms from
        """
        let run = Process()
        run.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        run.arguments = ["-"]
        let runIn = Pipe()
        let runOut = Pipe()
        let runErr = Pipe()
        run.standardInput = runIn
        run.standardOutput = runOut
        run.standardError = runErr
        try run.run()
        try runIn.fileHandleForWriting.write(contentsOf: Data(evalScript.utf8))
        try runIn.fileHandleForWriting.close()
        let stdout = String(data: runOut.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stderr = String(data: runErr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        run.waitUntilExit()

        XCTAssertEqual(run.terminationStatus, 0, "Class evaluation must not throw -2753: \(stderr)")
        XCTAssertEqual(stdout, "NORMAL,NORMAL,DESKTOP,SKIP,SKIP")
    }

    func testFinderAndQSpaceProvidersFallBackToAXWhenAppleScriptReturnsEmptyOutput() async {
        let finderID = FinderProvider.bundleIdentifier
        let qspaceID = QSpaceProvider.proBundleIdentifier
        let emptyExecutor = MockAppleScriptExecutor { _, _, _, _ in "" }
        let runningQuery = MockApplicationQuery(
            installed: [finderID, qspaceID],
            running: [
                finderID: [RunningAppInstance(bundleIdentifier: finderID, processIdentifier: 1473)],
                qspaceID: [RunningAppInstance(bundleIdentifier: qspaceID, processIdentifier: 53786)]
            ]
        )
        let axReader = MockAXFolderReader(candidatesByPID: [
            1473: [
                AXWindowFolderCandidate(rawLocation: "file:///Users/lesir/code/fos/", windowTitle: "fos", windowIndex: 1, isActive: true)
            ],
            53786: [
                AXWindowFolderCandidate(rawLocation: "/Users/lesir/Projects", windowTitle: "Projects", windowIndex: 1, isActive: true)
            ]
        ])

        let finder = FinderProvider(
            executor: emptyExecutor,
            appQuery: runningQuery,
            axReader: axReader,
            fileSystem: PermissiveFileSystem()
        )
        let qspace = QSpaceProvider(
            executor: emptyExecutor,
            appQuery: runningQuery,
            axReader: axReader,
            fileSystem: PermissiveFileSystem()
        )

        let finderEntries = await finder.fetchOpenFolders()
        let qspaceEntries = await qspace.fetchOpenFolders()

        XCTAssertEqual(finderEntries.map(\.path), ["/Users/lesir/code/fos"])
        XCTAssertEqual(qspaceEntries.map(\.path), ["/Users/lesir/Projects"])
        XCTAssertEqual(axReader.calledPIDs, [1473, 53786])
    }

    func testSystemAXFolderReaderPrimaryLocationPriorityProxyAndPathBarLeafSelection() {
        // 1. AXDocument takes priority when present
        XCTAssertEqual(
            SystemAXFolderReader.selectPrimaryFinderLocation(
                document: "file:///Users/lesir/DocFolder/",
                windowURL: "file:///Users/lesir/URLFolder/",
                proxyLocation: "file:///Users/lesir/ProxyFolder/",
                titleElementLocation: nil,
                windowTitle: "DocFolder"
            ),
            "file:///Users/lesir/DocFolder/"
        )

        // 2. When AXDocument is absent (modern macOS Finder), AXProxy -> AXURL is used!
        XCTAssertEqual(
            SystemAXFolderReader.selectPrimaryFinderLocation(
                document: nil,
                windowURL: nil,
                proxyLocation: "file:///Users/lesir/code/fos/",
                titleElementLocation: nil,
                windowTitle: "fos"
            ),
            "file:///Users/lesir/code/fos/"
        )

        // 3. Plain folder names in AXTitle must never be treated as paths; fall through to toolbar/path bar
        XCTAssertEqual(
            SystemAXFolderReader.selectPrimaryFinderLocation(
                document: nil,
                windowURL: nil,
                proxyLocation: nil,
                titleElementLocation: nil,
                windowTitle: "访达",
                toolbarLocations: [],
                pathBarItems: [
                    "file:///",
                    "file:///Users/",
                    "file:///Users/lesir/",
                    "file:///Users/lesir/Downloads/"
                ]
            ),
            "file:///Users/lesir/Downloads/"
        )

        // 4. POSIX path in AXTitle (_FXShowPosixPathInTitle) works cleanly
        XCTAssertEqual(
            SystemAXFolderReader.selectPrimaryFinderLocation(
                document: nil,
                windowURL: nil,
                proxyLocation: nil,
                titleElementLocation: nil,
                windowTitle: "/Users/lesir/Documents"
            ),
            "/Users/lesir/Documents"
        )

        // 5. Path bar leaf helper ignores ancestor segments and non-path labels
        XCTAssertEqual(
            SystemAXFolderReader.selectPathBarLeafLocation(from: [
                "/",
                "/Users",
                "/Users/lesir",
                "/Users/lesir/code/fos",
                "invalid label"
            ]),
            "/Users/lesir/code/fos"
        )
        XCTAssertNil(SystemAXFolderReader.selectPathBarLeafLocation(from: ["Downloads", "missing value", ""]))
    }

    func testAppleScriptExecutorReChecksLiveTCCDuringCooldownAndPostsConsentNotification() async throws {
        let finderID = FinderProvider.bundleIdentifier
        let runningQuery = MockApplicationQuery(
            installed: [finderID],
            running: [finderID: [RunningAppInstance(bundleIdentifier: finderID, processIdentifier: 1473)]]
        )

        final class TCCState: @unchecked Sendable {
            private let lock = NSLock()
            var nonInteractiveStatus: OSStatus = OSStatus(errAEEventWouldRequireUserConsent)
            var interactiveStatus: OSStatus = OSStatus(errAEEventWouldRequireUserConsent)
            var interactiveCalls = 0
            var nonInteractiveCalls = 0

            func probe(_ ask: Bool) -> OSStatus {
                lock.withLock {
                    if ask {
                        interactiveCalls += 1
                        return interactiveStatus
                    } else {
                        nonInteractiveCalls += 1
                        return nonInteractiveStatus
                    }
                }
            }
        }

        let state = TCCState()
        let clock = ManualClock()
        let executor = AppleScriptExecutor(
            appQuery: runningQuery,
            consentPolicy: .promptOnceInAppBundle(cooldownSeconds: 60),
            permissionCheckTimeout: 0.3,
            screenLockChecker: { false },
            isAppBundleChecker: { true },
            permissionProbe: { _, ask in state.probe(ask) },
            now: { clock.now() },
            subprocessRunner: { _, _, _ in "ok-after-grant" }
        )

        // 1. First execute sees -1744 and triggers one unresolved background consent attempt
        do {
            _ = try await executor.execute(source: "return \"ok\"", targetBundleIdentifier: finderID, timeout: 1.0)
            XCTFail("Expected requiresUserConsent")
        } catch let error as AppleScriptError {
            XCTAssertEqual(error, .requiresUserConsent(bundleIdentifier: finderID))
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(state.interactiveCalls, 1)

        // 2. Within 60s cooldown while still -1744, execute re-checks non-interactive TCC
        //    WITHOUT triggering a second interactive prompt!
        clock.advance(by: 5)
        do {
            _ = try await executor.execute(source: "return \"ok\"", targetBundleIdentifier: finderID, timeout: 1.0)
            XCTFail("Expected requiresUserConsent")
        } catch let error as AppleScriptError {
            XCTAssertEqual(error, .requiresUserConsent(bundleIdentifier: finderID))
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(state.interactiveCalls, 1, "Prompt cooldown must throttle repeated interactive prompts")
        XCTAssertGreaterThanOrEqual(state.nonInteractiveCalls, 2, "Cooldown must NOT block live non-interactive TCC checks")

        // 3. User manually grants permission in System Settings only 10s later (still inside 60s cooldown):
        //    Executor must immediately detect `.authorized` and execute without waiting 60 seconds!
        clock.advance(by: 5)
        state.nonInteractiveStatus = noErr
        XCTAssertEqual(executor.automationPermissionStatus(for: finderID), .authorized)
        let output = try await executor.execute(source: "return \"ok\"", targetBundleIdentifier: finderID, timeout: 1.0)
        XCTAssertEqual(output, "ok-after-grant")

        // 4. Explicit requestAutomationPermission returning noErr posts .fosAutomationPermissionDidResolve
        let expectation = XCTestExpectation(description: "Consent resolution notification posted")
        let token = NotificationCenter.default.addObserver(
            forName: .fosAutomationPermissionDidResolve,
            object: nil,
            queue: nil
        ) { note in
            let bundle = note.userInfo?[AppleScriptExecutor.consentBundleIdentifierUserInfoKey] as? String
            let code = note.userInfo?[AppleScriptExecutor.consentStatusUserInfoKey] as? Int
            if bundle == finderID && code == Int(noErr) {
                expectation.fulfill()
            }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        state.interactiveStatus = noErr
        let granted = await executor.requestAutomationPermission(for: finderID)
        XCTAssertEqual(granted, .authorized)
        await fulfillment(of: [expectation], timeout: 1.0)
    }

    func testAppleScriptExecutorFallsBackToInProcessNSAppleScriptWhenOsascriptFailsWith1743AfterAuthorizedPreflight() async throws {
        let finderID = FinderProvider.bundleIdentifier
        let runningQuery = MockApplicationQuery(
            installed: [finderID],
            running: [finderID: [RunningAppInstance(bundleIdentifier: finderID, processIdentifier: 1473)]]
        )

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _value = 0
            func increment() -> Int { lock.withLock { _value += 1; return _value } }
            var value: Int { lock.withLock { _value } }
        }

        let subprocessCalls = Counter()
        let executor = AppleScriptExecutor(
            appQuery: runningQuery,
            consentPolicy: .neverPrompt,
            permissionProbe: { _, _ in noErr },
            subprocessRunner: { _, bundleID, _ in
                _ = subprocessCalls.increment()
                throw AppleScriptError.permissionDenied(bundleIdentifier: bundleID)
            }
            // Leave inProcessRunner == nil so REAL in-process NSAppleScript runs on a pure local script!
        )

        // First call: subprocess throws -1743 despite in-process noErr -> falls back to real NSAppleScript!
        let first = try await executor.execute(
            source: "return \"in-process-中文-ok\"",
            targetBundleIdentifier: finderID,
            timeout: 2.0
        )
        XCTAssertEqual(first, "in-process-中文-ok")
        XCTAssertEqual(subprocessCalls.value, 1)

        // Second call: bundleID is remembered as in-process preferred -> goes straight to NSAppleScript!
        let second = try await executor.execute(
            source: "return \"second-direct-ok\"",
            targetBundleIdentifier: finderID,
            timeout: 2.0
        )
        XCTAssertEqual(second, "second-direct-ok")
        XCTAssertEqual(subprocessCalls.value, 1, "Subsequent calls should reuse in-process execution without failing osascript again")
    }

    func testProviderAggregatorDoesNotCacheTransientEmptyLiveResultsAndInvalidatesOnConsentResolution() async {
        final class MutableFinderProvider: FileManagerProvider, @unchecked Sendable {
            let kind: FileManagerKind = .finder
            let isInstalled = true
            let isRunning = true
            private let lock = NSLock()
            private var _entries: [FolderEntry] = []
            private var _fetchCount = 0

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

        let finder = MutableFinderProvider()
        let clock = ManualClock()
        let center = NotificationCenter()
        let aggregator = ProviderAggregator(
            providers: [finder],
            cacheTTL: 10.0,
            now: { clock.now() },
            notificationCenter: center
        )

        // 1. Transient empty live fetch must NOT be cached!
        let initial = await aggregator.fetchAllFolders(enabledKinds: [.finder], favorites: [], recents: [])
        XCTAssertTrue(initial.isEmpty)
        XCTAssertEqual(finder.fetchCount, 1)

        // Immediately after Finder folders become available (still within cacheTTL), next fetch must re-query live
        finder.setEntries([
            FolderEntry(url: URL(fileURLWithPath: "/Users/lesir/code/fos"), source: .finder, isActive: true, rank: 0)
        ])
        let recovered = await aggregator.fetchAllFolders(enabledKinds: [.finder], favorites: [], recents: [])
        XCTAssertEqual(recovered.map(\.path), ["/Users/lesir/code/fos"])
        XCTAssertEqual(finder.fetchCount, 2)

        // 2. Non-empty result IS cached within TTL...
        let cached = await aggregator.fetchAllFolders(enabledKinds: [.finder], favorites: [], recents: [])
        XCTAssertEqual(cached.map(\.path), ["/Users/lesir/code/fos"])
        XCTAssertEqual(finder.fetchCount, 2)

        // 3. ...until .fosAutomationPermissionDidResolve invalidates cache immediately!
        finder.setEntries([
            FolderEntry(url: URL(fileURLWithPath: "/Users/lesir/Downloads"), source: .finder, isActive: true, rank: 0)
        ])
        center.post(name: .fosAutomationPermissionDidResolve, object: nil)
        let postConsent = await aggregator.fetchAllFolders(enabledKinds: [.finder], favorites: [], recents: [])
        XCTAssertEqual(postConsent.map(\.path), ["/Users/lesir/Downloads"])
        XCTAssertEqual(finder.fetchCount, 3)
    }

    // MARK: - QSpace SDEF WinD Code, AX Path Scan & Serialized Multi-App TCC Consent Tests

    func testQSpaceAppleScriptCompilesToQSpaceSuiteWinDWithoutStandardSuiteCollision() throws {
        let source = QSpaceProvider.appleScriptSource(forBundleIdentifier: QSpaceProvider.proBundleIdentifier)
        let tempScpt = FileManager.default.temporaryDirectory
            .appendingPathComponent("fos-qspace-script-\(UUID().uuidString).scpt")
        defer { try? FileManager.default.removeItem(at: tempScpt) }

        let compile = Process()
        compile.executableURL = URL(fileURLWithPath: "/usr/bin/osacompile")
        compile.arguments = ["-o", tempScpt.path, "-"]
        let compileIn = Pipe()
        let compileErr = Pipe()
        compile.standardInput = compileIn
        compile.standardError = compileErr
        try compile.run()
        try compileIn.fileHandleForWriting.write(contentsOf: Data(source.utf8))
        try compileIn.fileHandleForWriting.close()
        compile.waitUntilExit()

        let compileStderr = String(data: compileErr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        XCTAssertEqual(compile.terminationStatus, 0, "QSpace AppleScript must compile cleanly: \(compileStderr)")

        let bytecode = try Data(contentsOf: tempScpt)
        func countOccurrences(of fourCC: String) -> Int {
            let needle = Data(fourCC.utf8)
            guard !needle.isEmpty, bytecode.count >= needle.count else { return 0 }
            var count = 0
            var searchStart = bytecode.startIndex
            while let range = bytecode.range(of: needle, in: searchStart..<bytecode.endIndex) {
                count += 1
                searchStart = range.upperBound
            }
            return count
        }

        // CRITICAL REGRESSION CHECK: QSpace.sdef declares both Standard Suite `window` (`cwin` / NSWindow)
        // and QSpace Suite `window` (`WinD` / ASWindow). Compiling bare `every window` binds to `cwin`,
        // causing every QSpace folder fetch to return empty output.
        XCTAssertEqual(countOccurrences(of: "cwin"), 0, "QSpace AppleScript must NEVER bind window to Standard Suite cwin")
        XCTAssertGreaterThanOrEqual(countOccurrences(of: "WinD"), 2, "QSpace AppleScript must bind window to QSpace Suite WinD")
        XCTAssertGreaterThanOrEqual(countOccurrences(of: "AtPn"), 2, "Must reference QSpace activated pane (AtPn)")
        XCTAssertGreaterThanOrEqual(countOccurrences(of: "PanE"), 2, "Must reference QSpace pane (PanE)")
        XCTAssertGreaterThanOrEqual(countOccurrences(of: "QsTb"), 2, "Must reference QSpace tab (QsTb)")
        XCTAssertGreaterThanOrEqual(countOccurrences(of: "RtIt"), 6, "Must reference QSpace root item (RtIt)")
        XCTAssertGreaterThanOrEqual(countOccurrences(of: "UlSr"), 6, "Must reference QSpace urlstr (UlSr)")

        let decompile = Process()
        decompile.executableURL = URL(fileURLWithPath: "/usr/bin/osadecompile")
        decompile.arguments = [tempScpt.path]
        let decompileOut = Pipe()
        decompile.standardOutput = decompileOut
        try decompile.run()
        let decompiled = String(data: decompileOut.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        decompile.waitUntilExit()

        XCTAssertEqual(decompile.terminationStatus, 0)
        // If QSpace Pro is installed on this host, osadecompile resolves QSpace.sdef human terms cleanly.
        if SystemApplicationQuery.shared.isInstalled(bundleIdentifier: QSpaceProvider.proBundleIdentifier) {
            XCTAssertTrue(decompiled.contains("every window"))
            XCTAssertTrue(decompiled.contains("activated pane"))
            XCTAssertTrue(decompiled.contains("root item"))
            XCTAssertTrue(decompiled.contains("urlstr"))
            XCTAssertTrue(decompiled.contains("every pane"))
            XCTAssertTrue(decompiled.contains("every tab"))
        }
    }

    func testSystemAXFolderReaderPathScanSkipsContentListsAndRecognizesQSpaceComboBox() {
        // Content-heavy subtrees must be pruned so AX traversal reaches deep address/path bars.
        for skippedRole in ["AXOutline", "AXTable", "AXBrowser", "AXList", "AXScrollBar", "AXImage", "AXMenu", "AXMenuBar"] {
            XCTAssertTrue(
                SystemAXFolderReader.shouldSkipSubtreeInPathScan(role: skippedRole),
                "Expected \(skippedRole) to be skipped in path scan"
            )
        }
        for traversedRole in ["AXSplitGroup", "AXGroup", "AXTabGroup", "AXToolbar", "AXScrollArea", "AXComboBox", "AXTextField"] {
            XCTAssertFalse(
                SystemAXFolderReader.shouldSkipSubtreeInPathScan(role: traversedRole),
                "Expected \(traversedRole) to be traversed in path scan"
            )
        }

        // QSpace's JHSPathView uses NSComboBox (AXComboBox) alongside AXTextField / AXPathControl / AXTabGroup.
        for pathRole in ["AXComboBox", "AXTextField", "AXStaticText", "AXButton", "AXTabGroup", "AXToolbar", "AXPathControl"] {
            XCTAssertTrue(
                SystemAXFolderReader.isPathBearingRole(pathRole),
                "Expected \(pathRole) to be recognized as path-bearing"
            )
        }
    }

    func testAppleScriptExecutorSerializesMultiAppAutomationConsentWithoutStarvation() async throws {
        let finderID = FinderProvider.bundleIdentifier
        let qspaceID = QSpaceProvider.proBundleIdentifier
        let bloomID = BloomProvider.bundleIdentifier

        let runningQuery = MockApplicationQuery(
            installed: [finderID, qspaceID, bloomID],
            running: [
                finderID: [RunningAppInstance(bundleIdentifier: finderID, processIdentifier: 1473)],
                qspaceID: [RunningAppInstance(bundleIdentifier: qspaceID, processIdentifier: 53786)],
                bloomID: [RunningAppInstance(bundleIdentifier: bloomID, processIdentifier: 8888)]
            ]
        )

        final class SerialConsentHarness: @unchecked Sendable {
            private let lock = NSLock()
            private var statuses: [String: OSStatus]
            private var activeInteractiveCount = 0
            private var _maxConcurrentInteractive = 0
            private var _promptOrder: [String] = []
            private var gates: [String: DispatchSemaphore] = [:]
            private var startedSemaphores: [String: DispatchSemaphore] = [:]

            init(initialStatuses: [String: OSStatus]) {
                self.statuses = initialStatuses
                for bid in initialStatuses.keys {
                    gates[bid] = DispatchSemaphore(value: 0)
                    startedSemaphores[bid] = DispatchSemaphore(value: 0)
                }
            }

            func probe(bundleID: String, ask: Bool) -> OSStatus {
                if !ask {
                    return lock.withLock { statuses[bundleID] ?? OSStatus(errAEEventWouldRequireUserConsent) }
                }

                let (gate, started): (DispatchSemaphore?, DispatchSemaphore?) = lock.withLock {
                    activeInteractiveCount += 1
                    _maxConcurrentInteractive = max(_maxConcurrentInteractive, activeInteractiveCount)
                    _promptOrder.append(bundleID)
                    return (gates[bundleID], startedSemaphores[bundleID])
                }
                started?.signal()
                _ = gate?.wait(timeout: .now() + 3.0)

                return lock.withLock {
                    activeInteractiveCount -= 1
                    statuses[bundleID] = noErr
                    return noErr
                }
            }

            func waitForPromptStart(of bundleID: String, timeout: TimeInterval = 2.0) -> Bool {
                startedSemaphores[bundleID]?.wait(timeout: .now() + timeout) == .success
            }

            func allowPrompt(of bundleID: String) {
                gates[bundleID]?.signal()
            }

            var maxConcurrentInteractive: Int { lock.withLock { _maxConcurrentInteractive } }
            var promptOrder: [String] { lock.withLock { _promptOrder } }
        }

        // Finder & QSpace both require consent (-1744); Bloom is already authorized (noErr).
        let harness = SerialConsentHarness(initialStatuses: [
            finderID: OSStatus(errAEEventWouldRequireUserConsent),
            qspaceID: OSStatus(errAEEventWouldRequireUserConsent),
            bloomID: noErr
        ])

        final class ResolvedRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var resolved: [String] = []
            func append(_ id: String) { lock.withLock { resolved.append(id) } }
            var snapshot: [String] { lock.withLock { resolved } }
        }
        let resolvedRecorder = ResolvedRecorder()
        let observer = NotificationCenter.default.addObserver(
            forName: .fosAutomationPermissionDidResolve,
            object: nil,
            queue: nil
        ) { note in
            if let bid = note.userInfo?[AppleScriptExecutor.consentBundleIdentifierUserInfoKey] as? String {
                resolvedRecorder.append(bid)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let executor = AppleScriptExecutor(
            appQuery: runningQuery,
            consentPolicy: .promptOnceInAppBundle(cooldownSeconds: 60),
            permissionCheckTimeout: 0.3,
            screenLockChecker: { false },
            isAppBundleChecker: { true },
            permissionProbe: { bundleID, ask in
                harness.probe(bundleID: bundleID, ask: ask)
            },
            subprocessRunner: { _, bundleID, _ in "ok:\(bundleID ?? "")" }
        )

        // 1. Trigger Finder first so its consent alert is actively open on screen.
        do {
            _ = try await executor.execute(source: "return \"finder\"", targetBundleIdentifier: finderID, timeout: 1.0)
            XCTFail("Expected Finder requiresUserConsent")
        } catch let error as AppleScriptError {
            XCTAssertEqual(error, .requiresUserConsent(bundleIdentifier: finderID))
        }
        XCTAssertTrue(harness.waitForPromptStart(of: finderID), "Finder consent prompt should start immediately")

        // 2. While Finder's consent modal is open, QSpace and Bloom are queried concurrently.
        //    QSpace must be queued (NOT dropped!) and Bloom (already authorized) must NOT get prompted after Finder finishes.
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                _ = try? await executor.execute(source: "return \"qspace\"", targetBundleIdentifier: qspaceID, timeout: 1.0)
            }
            group.addTask {
                _ = try? await executor.execute(source: "return \"bloom\"", targetBundleIdentifier: bloomID, timeout: 1.0)
            }
        }

        // Still only Finder prompt active right now
        XCTAssertEqual(harness.promptOrder, [finderID])

        // 3. User clicks Allow on Finder's prompt -> QSpace's queued prompt MUST automatically start next!
        harness.allowPrompt(of: finderID)
        XCTAssertTrue(harness.waitForPromptStart(of: qspaceID), "Queued QSpace consent prompt must start automatically after Finder finishes")
        XCTAssertEqual(harness.maxConcurrentInteractive, 1, "Must NEVER stack two concurrent TCC consent prompts")

        // 4. User clicks Allow on QSpace's prompt -> queue drains; Bloom is already authorized so NOT prompted!
        harness.allowPrompt(of: qspaceID)
        try? await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertEqual(harness.promptOrder, [finderID, qspaceID], "Both Finder and QSpace must be prompted sequentially; authorized Bloom skipped")
        XCTAssertEqual(harness.maxConcurrentInteractive, 1)
        XCTAssertEqual(executor.automationPermissionStatus(for: finderID), .authorized)
        XCTAssertEqual(executor.automationPermissionStatus(for: qspaceID), .authorized)
        XCTAssertEqual(executor.automationPermissionStatus(for: bloomID), .authorized)
        XCTAssertTrue(resolvedRecorder.snapshot.contains(finderID))
        XCTAssertTrue(resolvedRecorder.snapshot.contains(qspaceID))

        let qspaceOut = try await executor.execute(source: "return \"qspace\"", targetBundleIdentifier: qspaceID, timeout: 1.0)
        XCTAssertEqual(qspaceOut, "ok:\(qspaceID)")
    }

    // MARK: - QSpace -10008 Chained Property Specifier, Localized Breadcrumb AX, Streaming & Pre-Compiled Fast-Path Tests

    func testQSpaceAppleScriptNeverStoresRootItemOrActivatedPaneInIntermediateVariable() {
        for bundleID in QSpaceProvider.bundleIdentifiers {
            let source = QSpaceProvider.appleScriptSource(forBundleIdentifier: bundleID)
            let lines = source.split(whereSeparator: \.isNewline).map {
                $0.trimmingCharacters(in: .whitespaces)
            }

            // Storing bare `«property RtIt» of ...` or `«property AtPn» of ...` into a variable and
            // reading `«property UlSr» of <var>` throws -10008 in QSpace Pro ("The specified object
            // is a property, not an element"). Every lookup must chain directly in one expression.
            for line in lines {
                XCTAssertFalse(
                    line.hasPrefix("set ") && line.contains("to «property RtIt» of"),
                    "Must never assign bare «property RtIt» to an intermediate variable: \(line)"
                )
                XCTAssertFalse(
                    line.hasPrefix("set ") && line.contains("to «property AtPn» of"),
                    "Must never assign bare «property AtPn» to an intermediate variable: \(line)"
                )
            }
        }
    }

    func testSystemAXFolderReaderResolvesLocalizedQSpaceBreadcrumbsAndFileReferenceURLs() throws {
        struct ExplicitFileSystem: FileSystemChecking {
            let existingPaths: Set<String>
            init(_ paths: [String]) {
                self.existingPaths = Set(paths.map(FolderEntry.normalizePath))
            }
            func isExistingDirectory(atPath path: String) -> Bool {
                existingPaths.contains(FolderEntry.normalizePath(path))
            }
        }

        let fs = ExplicitFileSystem([
            "/",
            "/Users",
            "/Users/lesir",
            "/Users/lesir/Downloads",
            "/Users/lesir/Documents",
            "/Users/lesir/code",
            "/Users/lesir/code/fos",
            "/Volumes",
            "/Volumes/WorkSSD",
            "/Volumes/WorkSSD/Projects",
            "/Volumes/WorkSSD/Projects/FOS"
        ])
        let home = "/Users/lesir"

        // 1. Exact zh-Hans QSpace Pro breadcrumb buttons captured via cua-driver:
        //    ["Macintosh HD", "用户", "lesir", "下载"] -> "/Users/lesir/Downloads"
        XCTAssertEqual(
            SystemAXFolderReader.resolveBreadcrumbSegments(
                ["Macintosh HD", "用户", "lesir", "下载"],
                fileSystem: fs,
                homeDirectory: home,
                rootVolumeName: "Macintosh HD"
            ),
            "/Users/lesir/Downloads"
        )

        // 2. Deep project folder under localized Users breadcrumb
        XCTAssertEqual(
            SystemAXFolderReader.resolveBreadcrumbSegments(
                ["Macintosh HD", "用户", "lesir", "code", "fos"],
                fileSystem: fs,
                homeDirectory: home,
                rootVolumeName: "Macintosh HD"
            ),
            "/Users/lesir/code/fos"
        )

        // 3. Home-relative localized breadcrumb
        XCTAssertEqual(
            SystemAXFolderReader.resolveBreadcrumbSegments(
                ["lesir", "文稿"],
                fileSystem: fs,
                homeDirectory: home,
                rootVolumeName: "Macintosh HD"
            ),
            "/Users/lesir/Documents"
        )

        // 4. External volume breadcrumb
        XCTAssertEqual(
            SystemAXFolderReader.resolveBreadcrumbSegments(
                ["WorkSSD", "Projects", "FOS"],
                fileSystem: fs,
                homeDirectory: home,
                rootVolumeName: "Macintosh HD"
            ),
            "/Volumes/WorkSSD/Projects/FOS"
        )

        // 5. Non-existent or invalid breadcrumb trail returns nil
        XCTAssertNil(
            SystemAXFolderReader.resolveBreadcrumbSegments(
                ["Macintosh HD", "用户", "lesir", "MissingDir"],
                fileSystem: fs,
                homeDirectory: home,
                rootVolumeName: "Macintosh HD"
            )
        )

        // 6. Real macOS file reference URL (`file:///.file/id=...`) resolves to standardized directory URL
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fos-fileref-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        if let cfRefURL = CFURLCreateFileReferenceURL(kCFAllocatorDefault, tempDir as CFURL, nil)?.takeRetainedValue() {
            let rawRefString = CFURLGetString(cfRefURL) as String
            XCTAssertTrue(rawRefString.contains("/.file/id="), "Expected real macOS file reference URL, got \(rawRefString)")
            let resolved = FolderPathNormalizer.resolveLocalDirectoryURL(
                from: rawRefString,
                mode: .fileURLOnly,
                fileSystem: SystemFileSystemChecker.shared
            )
            let expectedPath = FolderEntry.normalizePath(tempDir.standardizedFileURL.path(percentEncoded: false))
            XCTAssertEqual(resolved.map { FolderEntry.normalizePath($0.path(percentEncoded: false)) }, expectedPath)
        } else {
            XCTFail("Expected CFURLCreateFileReferenceURL to succeed for temporary directory")
        }
    }

    func testProviderAggregatorStreamingNeverBlocksFastFinderBehindSlowQSpaceAndHydratesCachedSnapshot() async {
        let finder = MockFileManagerProvider(
            kind: .finder,
            isInstalled: true,
            isRunning: true,
            delayNanoseconds: 5_000_000, // 5ms fast provider
            entries: [
                FolderEntry(url: URL(fileURLWithPath: "/Users/lesir/Documents"), source: .finder, isActive: true, rank: 0)
            ]
        )
        let qspace = MockFileManagerProvider(
            kind: .qspace,
            isInstalled: true,
            isRunning: true,
            delayNanoseconds: 220_000_000, // 220ms slower provider
            entries: [
                FolderEntry(url: URL(fileURLWithPath: "/Users/lesir/Downloads"), source: .qspace, isActive: true, rank: 0)
            ]
        )

        let aggregator = ProviderAggregator(providers: [finder, qspace], cacheTTL: 0.4)

        final class PartialRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var partials: [(elapsedMs: Double, paths: [String])] = []
            func record(elapsedMs: Double, paths: [String]) {
                lock.withLock { partials.append((elapsedMs, paths)) }
            }
            var snapshot: [(elapsedMs: Double, paths: [String])] {
                lock.withLock { partials }
            }
        }

        let recorder = PartialRecorder()
        let start = CFAbsoluteTimeGetCurrent()
        let finalEntries = await aggregator.refreshAllFoldersStreaming(
            enabledKinds: [.finder, .qspace],
            favorites: [],
            recents: [],
            onPartialUpdate: { partial in
                let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
                recorder.record(elapsedMs: elapsedMs, paths: partial.map(\.path))
            }
        )

        let partials = recorder.snapshot
        XCTAssertEqual(partials.count, 1, "Fast Finder must stream a partial snapshot before slow QSpace completes")
        if let firstPartial = partials.first {
            XCTAssertEqual(firstPartial.paths, ["/Users/lesir/Documents"])
            XCTAssertLessThan(firstPartial.elapsedMs, 120.0, "Finder partial must arrive immediately without waiting 220ms for QSpace")
        }
        XCTAssertEqual(Set(finalEntries.map(\.path)), Set(["/Users/lesir/Documents", "/Users/lesir/Downloads"]))

        // Synchronous warm snapshot must execute in < 2ms with zero provider fetches
        let tSnap = CFAbsoluteTimeGetCurrent()
        let warm = aggregator.cachedEntriesSnapshot(
            enabledKinds: [.finder, .qspace, .favorite],
            favorites: [URL(fileURLWithPath: "/Users/lesir/FavInstant")],
            recents: []
        )
        let snapMs = (CFAbsoluteTimeGetCurrent() - tSnap) * 1000
        XCTAssertLessThan(snapMs, 5.0)
        XCTAssertEqual(warm.map(\.path), ["/Users/lesir/Documents", "/Users/lesir/Downloads", "/Users/lesir/FavInstant"])
        XCTAssertEqual(finder.fetchCount, 1)
        XCTAssertEqual(qspace.fetchCount, 1)
    }

    func testAppleScriptExecutorUsesInProcessFastPathCachesAuthorizedStatusAndSkipsAXOnCancellation() async throws {
        let finderID = FinderProvider.bundleIdentifier
        let runningQuery = MockApplicationQuery(
            installed: [finderID],
            running: [finderID: [RunningAppInstance(bundleIdentifier: finderID, processIdentifier: 1473)]]
        )

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _count = 0
            func increment() -> Int { lock.withLock { _count += 1; return _count } }
            var count: Int { lock.withLock { _count } }
        }

        let probeCalls = Counter()
        let inProcessCalls = Counter()
        let clock = ManualClock()

        let executor = AppleScriptExecutor(
            appQuery: runningQuery,
            consentPolicy: .neverPrompt,
            permissionCheckTimeout: 0.2,
            authorizedCacheTTL: 15.0,
            permissionProbe: { _, _ in
                _ = probeCalls.increment()
                return noErr
            },
            now: { clock.now() },
            subprocessRunner: nil, // nil => production direct in-process fast path!
            inProcessRunner: { _, _, _ in
                let call = inProcessCalls.increment()
                return "fast-\(call)"
            }
        )

        let r1 = try await executor.execute(source: "return \"1\"", targetBundleIdentifier: finderID, timeout: 1.0)
        let r2 = try await executor.execute(source: "return \"1\"", targetBundleIdentifier: finderID, timeout: 1.0)
        let r3 = try await executor.execute(source: "return \"1\"", targetBundleIdentifier: finderID, timeout: 1.0)

        XCTAssertEqual([r1, r2, r3], ["fast-1", "fast-2", "fast-3"])
        XCTAssertEqual(inProcessCalls.count, 3, "Authorized target must execute directly in-process without forking osascript")
        XCTAssertEqual(probeCalls.count, 1, "Authorized TCC preflight must be cached across rapid calls within TTL")

        // Verify cancelled Task never falls back to AXUIElement
        let axReader = MockAXFolderReader(candidatesByPID: [
            1473: [AXWindowFolderCandidate(rawLocation: "/Users/lesir/ShouldNotReadAX", windowTitle: "No", windowIndex: 1, isActive: true)]
        ])
        let slowExecutor = MockAppleScriptExecutor { _, _, _, _ in
            throw CancellationError()
        }
        let finderProvider = FinderProvider(
            executor: slowExecutor,
            appQuery: runningQuery,
            axReader: axReader,
            fileSystem: PermissiveFileSystem()
        )
        let qspaceProvider = QSpaceProvider(
            executor: slowExecutor,
            appQuery: MockApplicationQuery(
                installed: [QSpaceProvider.proBundleIdentifier],
                running: [QSpaceProvider.proBundleIdentifier: [RunningAppInstance(bundleIdentifier: QSpaceProvider.proBundleIdentifier, processIdentifier: 1473)]]
            ),
            axReader: axReader,
            fileSystem: PermissiveFileSystem()
        )

        let cancelledFinderEntries = await finderProvider.fetchOpenFolders()
        let cancelledQSpaceEntries = await qspaceProvider.fetchOpenFolders()
        XCTAssertTrue(cancelledFinderEntries.isEmpty)
        XCTAssertTrue(cancelledQSpaceEntries.isEmpty)
        XCTAssertTrue(axReader.calledPIDs.isEmpty, "Cancelled tasks must abort immediately without running synchronous AX fallback")
    }

    // MARK: - Direct CoreServices AppleEvent Client & Low-CPU AX Watcher Tests

    func testDirectAppleEventClientProvidersAndQSpaceBatchAssemblyWithoutNSAppleScript() async {
        final class MockDirectAE: DirectAppleEventQuerying, @unchecked Sendable {
            let finderHandler: @Sendable () throws -> [DirectFinderWindowRecord]
            let qspaceHandler: @Sendable (String) throws -> [DirectQSpaceFolderRecord]
            private let lock = NSLock()
            private var _finderCalls = 0
            private var _qspaceCalls = 0

            init(
                finderHandler: @escaping @Sendable () throws -> [DirectFinderWindowRecord] = { [] },
                qspaceHandler: @escaping @Sendable (String) throws -> [DirectQSpaceFolderRecord] = { _ in [] }
            ) {
                self.finderHandler = finderHandler
                self.qspaceHandler = qspaceHandler
            }

            var finderCalls: Int { lock.withLock { _finderCalls } }
            var qspaceCalls: Int { lock.withLock { _qspaceCalls } }

            func queryFinderWindows(timeout: TimeInterval) async throws -> [DirectFinderWindowRecord] {
                lock.withLock { _finderCalls += 1 }
                return try finderHandler()
            }

            func queryQSpaceFolders(bundleIdentifier: String, timeout: TimeInterval) async throws -> [DirectQSpaceFolderRecord] {
                lock.withLock { _qspaceCalls += 1 }
                return try qspaceHandler(bundleIdentifier)
            }
        }

        // 1. Verify four-char code encoding matches CoreServices big-endian OSType layout
        XCTAssertEqual(DirectAppleEventClient.fourCharCode("WinD"), 0x57696E44)
        XCTAssertEqual(DirectAppleEventClient.fourCharCode("pURL"), 0x7055524C)
        XCTAssertEqual(DirectAppleEventClient.fourCharCode("ID  "), 0x49442020)

        // 2. Verify QSpace batch record assembly preserves active pane, secondary panes, and tab ordering
        let assembled = DirectAppleEventClient.assembleQSpaceBatchRecords(
            winCount: 2,
            winNames: ["Workspace 1", "Downloads"],
            activePaneIDs: ["P2", "P3"],
            paneIDsByWin: [["P1", "P2"], ["P3"]],
            paneURLsByWin: [
                ["file:///Users/lesir/code/alpha", "file:///Users/lesir/code/fos"],
                ["file:///Users/lesir/Downloads"]
            ],
            tabURLsByWin: [
                [["file:///Users/lesir/code/alpha-tab"], ["file:///Users/lesir/code/fos-tab"]],
                [["file:///Users/lesir/Downloads"]]
            ]
        )
        let parsedAssembled = QSpaceProvider.parseDirectRecords(
            assembled,
            fileSystem: PermissiveFileSystem(),
            homeDirectory: "/Users/lesir"
        )
        XCTAssertEqual(parsedAssembled.first?.path, "/Users/lesir/code/fos")
        XCTAssertEqual(parsedAssembled.first?.isActive, true)
        XCTAssertEqual(parsedAssembled.map(\.path), [
            "/Users/lesir/code/fos",
            "/Users/lesir/code/alpha",
            "/Users/lesir/code/fos-tab",
            "/Users/lesir/code/alpha-tab",
            "/Users/lesir/Downloads"
        ])

        // 3. FinderProvider & QSpaceProvider with DirectAppleEventClient never call AppleScriptExecutor
        let forbiddenScriptExecutor = MockAppleScriptExecutor { _, _, _, _ in
            XCTFail("NSAppleScript / osascript executor must NOT be invoked when DirectAppleEventClient is active")
            return ""
        }
        let directAE = MockDirectAE(
            finderHandler: {
                [
                    DirectFinderWindowRecord(windowIndex: 2, rawLocation: "file:///Users/lesir/Documents/", windowTitle: "文稿"),
                    DirectFinderWindowRecord(windowIndex: 1, rawLocation: "file:///Users/lesir/code/fos/", windowTitle: "fos"),
                    DirectFinderWindowRecord(windowIndex: 3, rawLocation: "/Users/lesir/.Trash", windowTitle: "废纸篓")
                ]
            },
            qspaceHandler: { _ in
                [
                    DirectQSpaceFolderRecord(windowIndex: 1, isActive: true, role: "active_pane", rawURL: "file:///Users/lesir/Downloads/", windowTitle: "下载"),
                    DirectQSpaceFolderRecord(windowIndex: 1, isActive: false, role: "pane", rawURL: "sftp://remote.example.com/data", windowTitle: "SFTP")
                ]
            }
        )
        let runningQuery = MockApplicationQuery(
            installed: [FinderProvider.bundleIdentifier, QSpaceProvider.proBundleIdentifier],
            running: [
                FinderProvider.bundleIdentifier: [RunningAppInstance(bundleIdentifier: FinderProvider.bundleIdentifier, processIdentifier: 1001)],
                QSpaceProvider.proBundleIdentifier: [RunningAppInstance(bundleIdentifier: QSpaceProvider.proBundleIdentifier, processIdentifier: 1002)]
            ]
        )

        let finder = FinderProvider(
            executor: forbiddenScriptExecutor,
            appQuery: runningQuery,
            axReader: MockAXFolderReader(),
            fileSystem: PermissiveFileSystem(),
            directAEClient: directAE
        )
        let qspace = QSpaceProvider(
            executor: forbiddenScriptExecutor,
            appQuery: runningQuery,
            axReader: MockAXFolderReader(),
            fileSystem: PermissiveFileSystem(),
            directAEClient: directAE
        )

        let finderEntries = await finder.fetchOpenFolders()
        let qspaceEntries = await qspace.fetchOpenFolders()

        XCTAssertEqual(directAE.finderCalls, 1)
        XCTAssertEqual(directAE.qspaceCalls, 1)
        XCTAssertTrue(forbiddenScriptExecutor.invocations.isEmpty)
        XCTAssertEqual(finderEntries.map(\.path), ["/Users/lesir/code/fos", "/Users/lesir/Documents"])
        XCTAssertEqual(finderEntries.map(\.isActive), [true, false])
        XCTAssertEqual(qspaceEntries.map(\.path), ["/Users/lesir/Downloads"])
        XCTAssertEqual(qspaceEntries.map(\.isActive), [true])

        // 4. DirectAE TCC denial falls back seamlessly to AXUIElement
        let deniedAE = MockDirectAE(
            finderHandler: { throw AppleScriptError.permissionDenied(bundleIdentifier: FinderProvider.bundleIdentifier) }
        )
        let axFallback = MockAXFolderReader(candidatesByPID: [
            1001: [AXWindowFolderCandidate(rawLocation: "file:///Users/lesir/Desktop/", windowTitle: "桌面", windowIndex: 1, isActive: true)]
        ])
        let fallbackFinder = FinderProvider(
            executor: forbiddenScriptExecutor,
            appQuery: runningQuery,
            axReader: axFallback,
            fileSystem: PermissiveFileSystem(),
            directAEClient: deniedAE
        )
        let fallbackEntries = await fallbackFinder.fetchOpenFolders()
        XCTAssertEqual(fallbackEntries.map(\.path), ["/Users/lesir/Desktop"])
        XCTAssertEqual(axFallback.calledPIDs, [1001])
    }

    @MainActor
    func testFileManagerAXWatcherDropsNoisyNotificationsAndGatesNonFrontmostEvents() async {
        // 1. Regression guard: NEVER subscribe to noisy high-frequency notifications that caused 22% idle CPU storms!
        let notifications = Set(FileManagerAXWatcher.watchedNotifications)
        XCTAssertFalse(notifications.contains(kAXValueChangedNotification as String))
        XCTAssertFalse(notifications.contains(kAXFocusedUIElementChangedNotification as String))
        XCTAssertFalse(notifications.contains(kAXUIElementDestroyedNotification as String))
        XCTAssertTrue(notifications.contains(kAXFocusedWindowChangedNotification as String))
        XCTAssertTrue(notifications.contains(kAXTitleChangedNotification as String))
        XCTAssertGreaterThanOrEqual(FileManagerAXWatcher.defaultDebounceInterval, 0.30)
        XCTAssertGreaterThanOrEqual(FileManagerAXWatcher.defaultMinimumRefreshInterval, 0.80)

        // 2. Verify PID gating suppresses non-frontmost background churn and debounces bursts into 1 callback
        var callbackCount = 0
        let watcher = FileManagerAXWatcher(
            appQuery: MockApplicationQuery(),
            debounceInterval: 0.05,
            minimumRefreshInterval: 0.05
        )
        defer { watcher.stop() }

        watcher.syncWatchedApplications(
            enabledKinds: [.finder, .qspace],
            isAccessibilityTrusted: false,
            shouldHandleEvent: { pid in pid == 2002 },
            onChange: { callbackCount += 1 }
        )

        // Ignored background PID (e.g. non-frontmost FinderSync extension churn) -> 0 callbacks
        for _ in 0..<5 {
            watcher.handleObservedEvent(from: 1001)
        }
        try? await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(callbackCount, 0, "Non-matching PID events must be suppressed completely")

        // Burst of 10 events from active PID coalesces into a single debounced callback
        for _ in 0..<10 {
            watcher.handleObservedEvent(from: 2002)
        }
        try? await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(callbackCount, 1, "Rapid AX bursts must coalesce into a single debounced refresh")
    }

    // MARK: - Phase 2 Performance, Coalescing, Dirty/TTL, TCC & RunningAppStateCache Tests

    func testRunningAppStateCacheZeroIPCHotPathAndLifecycleUpdates() async {
        final class MutableLookupState: @unchecked Sendable {
            private let lock = NSLock()
            var installedLookups = 0
            var runningLookups = 0
            var installed: Set<String> = [FinderProvider.bundleIdentifier]
            var running: [String: [RunningAppInstance]] = [
                FinderProvider.bundleIdentifier: [RunningAppInstance(bundleIdentifier: FinderProvider.bundleIdentifier, processIdentifier: 4100)]
            ]
            var alivePIDs: Set<pid_t> = [4100, 4200]
            var uptime: TimeInterval = 100.0

            func isInstalled(_ id: String) -> Bool {
                lock.withLock {
                    installedLookups += 1
                    return installed.contains(id)
                }
            }

            func runningInstances(_ id: String) -> [RunningAppInstance] {
                lock.withLock {
                    runningLookups += 1
                    return running[id] ?? []
                }
            }

            func isAlive(_ pid: pid_t) -> Bool {
                lock.withLock { alivePIDs.contains(pid) }
            }

            func nowUptime() -> TimeInterval {
                lock.withLock { uptime }
            }

            func setDead(_ pid: pid_t) {
                lock.withLock { _ = alivePIDs.remove(pid) }
            }

            func setRunning(_ id: String, _ instances: [RunningAppInstance]) {
                lock.withLock { running[id] = instances }
            }

            func counts() -> (installed: Int, running: Int) {
                lock.withLock { (installedLookups, runningLookups) }
            }
        }

        let state = MutableLookupState()
        let wsCenter = NotificationCenter()
        let cache = RunningAppStateCache(
            installedLookup: { state.isInstalled($0) },
            runningLookup: { state.runningInstances($0) },
            pidAliveCheck: { state.isAlive($0) },
            installedCacheTTL: 60.0,
            uptimeProvider: { state.nowUptime() },
            workspaceNotificationCenter: wsCenter
        )
        let query = SystemApplicationQuery(stateCache: cache)

        // 1. First query seeds cache once
        XCTAssertTrue(query.isInstalled(bundleIdentifier: FinderProvider.bundleIdentifier))
        XCTAssertTrue(query.isRunning(bundleIdentifier: FinderProvider.bundleIdentifier))
        XCTAssertFalse(query.isRunning(bundleIdentifier: QSpaceProvider.proBundleIdentifier))
        let afterSeed = state.counts()
        XCTAssertEqual(afterSeed.installed, 1)
        XCTAssertEqual(afterSeed.running, 2)

        // 2. Repeated hot-path queries make ZERO live lookups and stay well under 0.15ms per call
        let t0 = CFAbsoluteTimeGetCurrent()
        for _ in 0..<200 {
            _ = query.isRunning(bundleIdentifier: FinderProvider.bundleIdentifier)
            _ = query.isRunning(bundleIdentifier: QSpaceProvider.proBundleIdentifier)
            _ = query.isInstalled(bundleIdentifier: FinderProvider.bundleIdentifier)
        }
        let avgMs = ((CFAbsoluteTimeGetCurrent() - t0) * 1000.0) / 200.0
        XCTAssertLessThan(avgMs, 0.15, "Zero-IPC RunningAppStateCache hot path must stay < 0.15ms")
        let afterHotLoop = state.counts()
        XCTAssertEqual(afterHotLoop.installed, 1, "Installed lookup must stay cached")
        XCTAssertEqual(afterHotLoop.running, 2, "Running lookup must stay cached with 0 IPCs")

        // 3. App launch updates cache immediately without extra live lookups
        cache.recordApplicationLaunched(bundleIdentifier: QSpaceProvider.proBundleIdentifier, processIdentifier: 4200)
        XCTAssertTrue(query.isInstalled(bundleIdentifier: QSpaceProvider.proBundleIdentifier))
        XCTAssertEqual(query.runningInstances(bundleIdentifier: QSpaceProvider.proBundleIdentifier).map(\.processIdentifier), [4200])
        XCTAssertEqual(state.counts().running, 2)

        // 4. Dead PID is pruned immediately via pidAliveCheck even before terminate notification
        state.setDead(4200)
        XCTAssertFalse(query.isRunning(bundleIdentifier: QSpaceProvider.proBundleIdentifier))

        // 5. Explicit terminate removes running PID cleanly
        cache.recordApplicationTerminated(bundleIdentifier: FinderProvider.bundleIdentifier, processIdentifier: 4100)
        XCTAssertFalse(query.isRunning(bundleIdentifier: FinderProvider.bundleIdentifier))
        XCTAssertEqual(state.counts().running, 2)

        // 6. System wake invalidates cache so next lookup reconciles fresh live state
        state.setRunning(FinderProvider.bundleIdentifier, [RunningAppInstance(bundleIdentifier: FinderProvider.bundleIdentifier, processIdentifier: 4100)])
        wsCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertTrue(query.isRunning(bundleIdentifier: FinderProvider.bundleIdentifier))
        XCTAssertEqual(state.counts().running, 3)
    }

    func testDirectAppleEventClientProcessWideSerializationAndCancellation() async throws {
        final class TransportSpy: @unchecked Sendable {
            private let lock = NSLock()
            private var inFlightByBundle: [String: Int] = [:]
            private var maxInFlightByBundle: [String: Int] = [:]
            private var totalInFlight = 0
            private var maxTotalInFlight = 0
            private var callCountByBundle: [String: Int] = [:]
            private var finderEmptyMode: Bool = false
            private var cancelAfterFirstQSpaceAE: (@Sendable () -> Void)?

            func setFinderEmptyMode(_ empty: Bool) {
                lock.withLock { finderEmptyMode = empty }
            }

            func setCancelAfterFirstQSpaceAE(_ handler: (@Sendable () -> Void)?) {
                lock.withLock { cancelAfterFirstQSpaceAE = handler }
            }

            func resetCounts() {
                lock.withLock {
                    callCountByBundle.removeAll()
                    maxInFlightByBundle.removeAll()
                    maxTotalInFlight = 0
                }
            }

            func snapshot() -> (
                maxPerBundle: [String: Int],
                maxTotal: Int,
                callsByBundle: [String: Int]
            ) {
                lock.withLock { (maxInFlightByBundle, maxTotalInFlight, callCountByBundle) }
            }

            func handle(event: NSAppleEventDescriptor, bundleID: String, sleepUs: UInt32) -> DirectAppleEventClient.SendOutcome {
                let (callNum, emptyFinder, cancelHook): (Int, Bool, (@Sendable () -> Void)?) = lock.withLock {
                    let count = (inFlightByBundle[bundleID] ?? 0) + 1
                    inFlightByBundle[bundleID] = count
                    maxInFlightByBundle[bundleID] = max(maxInFlightByBundle[bundleID] ?? 0, count)
                    totalInFlight += 1
                    maxTotalInFlight = max(maxTotalInFlight, totalInFlight)
                    let seq = (callCountByBundle[bundleID] ?? 0) + 1
                    callCountByBundle[bundleID] = seq
                    return (seq, finderEmptyMode, cancelAfterFirstQSpaceAE)
                }

                if sleepUs > 0 {
                    usleep(sleepUs)
                }

                defer {
                    lock.withLock {
                        inFlightByBundle[bundleID] = max(0, (inFlightByBundle[bundleID] ?? 1) - 1)
                        totalInFlight = max(0, totalInFlight - 1)
                    }
                }

                if bundleID == FinderProvider.bundleIdentifier {
                    if emptyFinder {
                        return .aeError(Int(errAENoSuchObject), "")
                    }
                    let list = NSAppleEventDescriptor.list()
                    list.insert(NSAppleEventDescriptor(string: "file:///Users/lesir/code/fos/"), at: 1)
                    list.insert(NSAppleEventDescriptor(string: "file:///Users/lesir/Desktop/"), at: 2)
                    return .descriptor(list)
                }

                if bundleID == QSpaceProvider.proBundleIdentifier {
                    if callNum == 1 {
                        cancelHook?()
                        if cancelHook != nil {
                            usleep(25_000)
                        }
                    }
                    let mod = ((callNum - 1) % 3) + 1
                    if mod == 1 {
                        // AE #1: PanE.RtIt.UlSr -> [[paneA, paneB]]
                        let outer = NSAppleEventDescriptor.list()
                        let win1 = NSAppleEventDescriptor.list()
                        win1.insert(NSAppleEventDescriptor(string: "file:///Users/lesir/Alpha/"), at: 1)
                        win1.insert(NSAppleEventDescriptor(string: "file:///Users/lesir/ActivePane/"), at: 2)
                        outer.insert(win1, at: 1)
                        return .descriptor(outer)
                    } else if mod == 2 {
                        // AE #2: AtPn.RtIt.UlSr -> [activePaneURL]
                        let apList = NSAppleEventDescriptor.list()
                        apList.insert(NSAppleEventDescriptor(string: "file:///Users/lesir/ActivePane/"), at: 1)
                        return .descriptor(apList)
                    } else {
                        // AE #3: QsTb.RtIt.UlSr -> [[[paneATab], [paneBTab]]]
                        let outer = NSAppleEventDescriptor.list()
                        let win1 = NSAppleEventDescriptor.list()
                        let p1Tabs = NSAppleEventDescriptor.list()
                        p1Tabs.insert(NSAppleEventDescriptor(string: "file:///Users/lesir/AlphaTab/"), at: 1)
                        let p2Tabs = NSAppleEventDescriptor.list()
                        p2Tabs.insert(NSAppleEventDescriptor(string: "file:///Users/lesir/ActiveTab/"), at: 1)
                        win1.insert(p1Tabs, at: 1)
                        win1.insert(p2Tabs, at: 2)
                        outer.insert(win1, at: 1)
                        return .descriptor(outer)
                    }
                }

                return .descriptor(NSAppleEventDescriptor.list())
            }
        }

        let spy = TransportSpy()
        let runningQuery = MockApplicationQuery(
            installed: [FinderProvider.bundleIdentifier, QSpaceProvider.proBundleIdentifier],
            running: [
                FinderProvider.bundleIdentifier: [RunningAppInstance(bundleIdentifier: FinderProvider.bundleIdentifier, processIdentifier: 1001)],
                QSpaceProvider.proBundleIdentifier: [RunningAppInstance(bundleIdentifier: QSpaceProvider.proBundleIdentifier, processIdentifier: 1002)]
            ]
        )

        let client = DirectAppleEventClient(
            appQuery: runningQuery,
            authorizer: { _, _ in },
            cacheInvalidator: { _ in },
            eventSender: { event, bundleID, _ in
                spy.handle(event: event, bundleID: bundleID, sleepUs: 20_000)
            }
        )

        // 1. Three concurrent QSpace queries + one Finder query:
        //    - ALL AppleEvents MUST serialize process-wide (maxTotal == 1 -> eliminates AE.framework's
        //      process-global 503ms Mach reply-port collision between Finder and QSpace!).
        async let q1 = client.queryQSpaceFoldersResult(bundleIdentifier: QSpaceProvider.proBundleIdentifier, timeout: 2.0)
        async let q2 = client.queryQSpaceFoldersResult(bundleIdentifier: QSpaceProvider.proBundleIdentifier, timeout: 2.0)
        async let q3 = client.queryQSpaceFoldersResult(bundleIdentifier: QSpaceProvider.proBundleIdentifier, timeout: 2.0)
        async let f1 = client.queryFinderWindowsResult(timeout: 2.0)

        let (rQ1, rQ2, rQ3, rF1) = try await (q1, q2, q3, f1)
        let snap = spy.snapshot()

        XCTAssertEqual(snap.maxPerBundle[QSpaceProvider.proBundleIdentifier], 1, "Same target bundle ID must be strictly serialized")
        XCTAssertEqual(snap.maxTotal, 1, "All DirectAppleEventClient AESendMessage calls must serialize process-wide to prevent 503ms AE.framework reply-port stalls")
        XCTAssertEqual(snap.callsByBundle[FinderProvider.bundleIdentifier], 1, "Finder fast path must complete in exactly 1 AE")
        XCTAssertEqual(snap.callsByBundle[QSpaceProvider.proBundleIdentifier], 9, "Each QSpace 3-AE fast-path query must send exactly 3 AEs (3 * 3 = 9)")

        // Verify Finder 1-AE result ordering
        XCTAssertEqual(rF1.records.map(\.rawLocation), ["file:///Users/lesir/code/fos/", "file:///Users/lesir/Desktop/"])
        XCTAssertEqual(rF1.records.map(\.windowIndex), [1, 2])

        // Verify QSpace 3-AE fast path active pane & tab priority ordering
        for result in [rQ1, rQ2, rQ3] {
            let parsed = QSpaceProvider.parseDirectRecords(
                result.records,
                fileSystem: PermissiveFileSystem(),
                homeDirectory: "/Users/lesir"
            )
            XCTAssertEqual(parsed.map(\.path), [
                "/Users/lesir/ActivePane",
                "/Users/lesir/Alpha",
                "/Users/lesir/ActiveTab",
                "/Users/lesir/AlphaTab"
            ])
            XCTAssertEqual(parsed.first?.isActive, true)
        }

        // 2. Finder 0-window (-1728 errAENoSuchObject) returns .confirmedEmpty in exactly 1 AE (no sendCount)
        spy.resetCounts()
        spy.setFinderEmptyMode(true)
        let emptyFinder = try await client.queryFinderWindowsResult(timeout: 2.0)
        XCTAssertEqual(emptyFinder, .confirmedEmpty)
        XCTAssertEqual(spy.snapshot().callsByBundle[FinderProvider.bundleIdentifier], 1)

        // 3. Mid-flight Task cancellation stops BEFORE subsequent AEs are sent
        spy.resetCounts()
        final class TaskBox: @unchecked Sendable {
            private let lock = NSLock()
            private var task: Task<DirectAEQueryResult<DirectQSpaceFolderRecord>, Error>?
            func set(_ task: Task<DirectAEQueryResult<DirectQSpaceFolderRecord>, Error>) {
                lock.withLock { self.task = task }
            }
            func cancel() {
                lock.withLock { task }?.cancel()
            }
        }
        let taskBox = TaskBox()
        spy.setCancelAfterFirstQSpaceAE {
            taskBox.cancel()
        }
        let task = Task {
            try await client.queryQSpaceFoldersResult(bundleIdentifier: QSpaceProvider.proBundleIdentifier, timeout: 2.0)
        }
        taskBox.set(task)
        do {
            _ = try await task.value
            XCTFail("Expected cancelled QSpace DirectAE query to throw AppleScriptError.cancelled")
        } catch let err as AppleScriptError {
            XCTAssertEqual(err, .cancelled)
        }
        // Allow serial queue item to unwind cleanly
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertEqual(
            spy.snapshot().callsByBundle[QSpaceProvider.proBundleIdentifier],
            1,
            "Cancellation after AE #1 must abort before sending AE #2 or AE #3"
        )
    }

    func testConfirmedEmptyFromDirectAESuppressesAXFallbackForFinderQSpaceAndBloom() async throws {
        final class EmptyAndBloomMockDirectAE: DirectAppleEventQuerying, @unchecked Sendable {
            let finderResult: DirectAEQueryResult<DirectFinderWindowRecord>
            let qspaceResult: DirectAEQueryResult<DirectQSpaceFolderRecord>
            let bloomResult: DirectAEQueryResult<DirectBloomFolderRecord>?

            init(
                finderResult: DirectAEQueryResult<DirectFinderWindowRecord>,
                qspaceResult: DirectAEQueryResult<DirectQSpaceFolderRecord>,
                bloomResult: DirectAEQueryResult<DirectBloomFolderRecord>?
            ) {
                self.finderResult = finderResult
                self.qspaceResult = qspaceResult
                self.bloomResult = bloomResult
            }

            func queryFinderWindows(timeout: TimeInterval) async throws -> [DirectFinderWindowRecord] {
                finderResult.records
            }

            func queryQSpaceFolders(bundleIdentifier: String, timeout: TimeInterval) async throws -> [DirectQSpaceFolderRecord] {
                qspaceResult.records
            }

            func queryFinderWindowsResult(timeout: TimeInterval) async throws -> DirectAEQueryResult<DirectFinderWindowRecord> {
                finderResult
            }

            func queryQSpaceFoldersResult(bundleIdentifier: String, timeout: TimeInterval) async throws -> DirectAEQueryResult<DirectQSpaceFolderRecord> {
                qspaceResult
            }

            func queryBloomFoldersResult(timeout: TimeInterval) async throws -> DirectAEQueryResult<DirectBloomFolderRecord>? {
                bloomResult
            }
        }

        let runningQuery = MockApplicationQuery(
            installed: [FinderProvider.bundleIdentifier, QSpaceProvider.proBundleIdentifier, BloomProvider.bundleIdentifier],
            running: [
                FinderProvider.bundleIdentifier: [RunningAppInstance(bundleIdentifier: FinderProvider.bundleIdentifier, processIdentifier: 2001)],
                QSpaceProvider.proBundleIdentifier: [RunningAppInstance(bundleIdentifier: QSpaceProvider.proBundleIdentifier, processIdentifier: 2002)],
                BloomProvider.bundleIdentifier: [RunningAppInstance(bundleIdentifier: BloomProvider.bundleIdentifier, processIdentifier: 2003)]
            ]
        )
        let axReader = MockAXFolderReader(candidatesByPID: [
            2001: [AXWindowFolderCandidate(rawLocation: "/Users/lesir/ShouldNotHitFinderAX", windowIndex: 1, isActive: true)],
            2002: [AXWindowFolderCandidate(rawLocation: "/Users/lesir/ShouldNotHitQSpaceAX", windowIndex: 1, isActive: true)],
            2003: [AXWindowFolderCandidate(rawLocation: "/Users/lesir/ShouldNotHitBloomAX", windowIndex: 1, isActive: true)]
        ])
        let forbiddenExecutor = MockAppleScriptExecutor { _, _, _, _ in
            XCTFail("osascript executor must NOT run when DirectAE succeeded")
            return ""
        }

        // 1. `.confirmedEmpty` suppresses AX fallback across Finder, QSpace, and Bloom
        let confirmedEmptyAE = EmptyAndBloomMockDirectAE(
            finderResult: .confirmedEmpty,
            qspaceResult: .confirmedEmpty,
            bloomResult: .confirmedEmpty
        )
        let finder = FinderProvider(executor: forbiddenExecutor, appQuery: runningQuery, axReader: axReader, fileSystem: PermissiveFileSystem(), directAEClient: confirmedEmptyAE)
        let qspace = QSpaceProvider(executor: forbiddenExecutor, appQuery: runningQuery, axReader: axReader, fileSystem: PermissiveFileSystem(), directAEClient: confirmedEmptyAE)
        let bloom = BloomProvider(executor: forbiddenExecutor, appQuery: runningQuery, axReader: axReader, fileSystem: PermissiveFileSystem(), directAEClient: confirmedEmptyAE)

        let fEntries = await finder.fetchOpenFolders()
        let qEntries = await qspace.fetchOpenFolders()
        let bEntries = await bloom.fetchOpenFolders()
        XCTAssertTrue(fEntries.isEmpty)
        XCTAssertTrue(qEntries.isEmpty)
        XCTAssertTrue(bEntries.isEmpty)
        XCTAssertTrue(axReader.calledPIDs.isEmpty, ".confirmedEmpty must NEVER trigger AX fallback")

        // 2. Virtual/remote-only DirectAE records (Trash / sftp://) also suppress AX fallback
        let remoteOnlyAE = EmptyAndBloomMockDirectAE(
            finderResult: .records([DirectFinderWindowRecord(windowIndex: 1, rawLocation: "/Users/lesir/.Trash")]),
            qspaceResult: .records([DirectQSpaceFolderRecord(windowIndex: 1, isActive: true, role: "active_pane", rawURL: "sftp://host/data")]),
            bloomResult: .records([
                DirectBloomFolderRecord(windowIndex: 1, isActive: true, role: "window", rawLocation: "file:///Users/lesir/BloomDirect/"),
                DirectBloomFolderRecord(windowIndex: 1, isActive: false, role: "tab", rawLocation: "/Users/lesir/BloomTab")
            ])
        )
        let fRemote = await FinderProvider(executor: forbiddenExecutor, appQuery: runningQuery, axReader: axReader, fileSystem: PermissiveFileSystem(), directAEClient: remoteOnlyAE).fetchOpenFolders()
        let qRemote = await QSpaceProvider(executor: forbiddenExecutor, appQuery: runningQuery, axReader: axReader, fileSystem: PermissiveFileSystem(), directAEClient: remoteOnlyAE).fetchOpenFolders()
        let bDirect = await BloomProvider(executor: forbiddenExecutor, appQuery: runningQuery, axReader: axReader, fileSystem: PermissiveFileSystem(), directAEClient: remoteOnlyAE).fetchOpenFolders()

        XCTAssertTrue(fRemote.isEmpty)
        XCTAssertTrue(qRemote.isEmpty)
        XCTAssertEqual(bDirect.map(\.path), ["/Users/lesir/BloomDirect", "/Users/lesir/BloomTab"])
        XCTAssertEqual(bDirect.first?.isActive, true)
        XCTAssertTrue(axReader.calledPIDs.isEmpty, "Definitive DirectAE results must NEVER trigger AX fallback")

        // 3. Bloom SDEF XML parser extracts custom 4-char codes cleanly (0 OSA/YARA RAM)
        let sampleBloomSDEF = """
        <?xml version="1.0" encoding="UTF-8"?>
        <dictionary title="Bloom Terminology">
            <suite name="Standard Suite" code="????">
                <class name="window" code="cwin" description="Standard window"/>
            </suite>
            <suite name="Bloom Suite" code="BlmS">
                <class name="window" code="BlWn" description="Bloom window">
                    <property name="rootURL" code="rURL" type="text"/>
                    <property name="rootPath" code="rPth" type="text"/>
                </class>
                <class name="pane" code="BlPn"/>
                <class name="tab" code="BlTb"/>
            </suite>
        </dictionary>
        """
        let schema = BloomSDEFParser.parse(xmlData: Data(sampleBloomSDEF.utf8))
        XCTAssertEqual(schema?.windowClass, DirectAppleEventClient.fourCharCode("BlWn"))
        XCTAssertEqual(schema?.paneClass, DirectAppleEventClient.fourCharCode("BlPn"))
        XCTAssertEqual(schema?.tabClass, DirectAppleEventClient.fourCharCode("BlTb"))
        XCTAssertEqual(schema?.rootURLProperty, DirectAppleEventClient.fourCharCode("rURL"))
        XCTAssertEqual(schema?.rootPathProperty, DirectAppleEventClient.fourCharCode("rPth"))

        // 4. Bloom DirectAE returns nil when SDEF unavailable -> seamlessly falls back to AppleScriptExecutor
        let fallbackScript = MockAppleScriptExecutor { _, _, _, _ in
            "1\u{1F}1\u{1F}window\u{1F}file:///Users/lesir/BloomFallback/\u{1F}BloomFallback\u{1F}BloomFallback"
        }
        let nilBloomAE = EmptyAndBloomMockDirectAE(finderResult: .confirmedEmpty, qspaceResult: .confirmedEmpty, bloomResult: nil)
        let bFallback = await BloomProvider(executor: fallbackScript, appQuery: runningQuery, axReader: axReader, fileSystem: PermissiveFileSystem(), directAEClient: nilBloomAE).fetchOpenFolders()
        XCTAssertEqual(bFallback.map(\.path), ["/Users/lesir/BloomFallback"])
        XCTAssertEqual(fallbackScript.invocations.count, 1)
    }

    func testProviderAggregatorCoalescesConcurrentRefreshesAndCancellationPreservesSiblingWaiter() async {
        final class SlowTrackingProvider: FileManagerProvider, @unchecked Sendable {
            let kind: FileManagerKind
            let isInstalled = true
            let isRunning = true
            let delayNs: UInt64
            let entries: [FolderEntry]
            private let lock = NSLock()
            private var _fetchCount = 0
            private var _cancelledCount = 0

            init(kind: FileManagerKind, delayNs: UInt64, entries: [FolderEntry]) {
                self.kind = kind
                self.delayNs = delayNs
                self.entries = entries
            }

            var fetchCount: Int { lock.withLock { _fetchCount } }
            var cancelledCount: Int { lock.withLock { _cancelledCount } }

            func fetchOpenFolders() async -> [FolderEntry] {
                lock.withLock { _fetchCount += 1 }
                do {
                    try await Task.sleep(nanoseconds: delayNs)
                } catch {
                    lock.withLock { _cancelledCount += 1 }
                    return []
                }
                return entries
            }
        }

        let finder = SlowTrackingProvider(
            kind: .finder,
            delayNs: 90_000_000,
            entries: [FolderEntry(url: URL(fileURLWithPath: "/Users/lesir/CoalescedFinder"), source: .finder, isActive: true, rank: 0)]
        )
        let qspace = SlowTrackingProvider(
            kind: .qspace,
            delayNs: 110_000_000,
            entries: [FolderEntry(url: URL(fileURLWithPath: "/Users/lesir/CoalescedQSpace"), source: .qspace, isActive: false, rank: 0)]
        )

        let aggregator = ProviderAggregator(
            providers: [finder, qspace],
            cacheTTL: 0,
            freshRefreshWindow: 0,
            workspaceNotificationCenter: nil,
            distributedNotificationCenter: nil
        )

        // 1. Four concurrent refreshAllFolders / refreshAllFoldersStreaming calls coalesce into 1 fetch per provider
        async let r1 = aggregator.refreshAllFolders(enabledKinds: [.finder, .qspace], forceRefresh: true)
        async let r2 = aggregator.refreshAllFoldersStreaming(enabledKinds: [.finder, .qspace], forceRefresh: true)
        async let r3 = aggregator.refreshAllFolders(enabledKinds: [.finder, .qspace], forceRefresh: true)
        async let r4 = aggregator.fetchAllFolders(enabledKinds: [.finder, .qspace], favorites: [], recents: [])

        let results = await [r1, r2, r3, r4]
        XCTAssertEqual(finder.fetchCount, 1, "Concurrent callers must coalesce into 1 Finder fetch")
        XCTAssertEqual(qspace.fetchCount, 1, "Concurrent callers must coalesce into 1 QSpace fetch")
        for res in results {
            XCTAssertEqual(res.map(\.path), ["/Users/lesir/CoalescedFinder", "/Users/lesir/CoalescedQSpace"])
        }

        // 2. Cancelling one waiter does NOT abort a sibling waiter sharing the same in-flight fetch
        let taskA = Task {
            await aggregator.refreshAllFolders(enabledKinds: [.finder], forceRefresh: true)
        }
        try? await Task.sleep(nanoseconds: 15_000_000)
        let taskB = Task {
            await aggregator.refreshAllFolders(enabledKinds: [.finder], forceRefresh: true)
        }
        try? await Task.sleep(nanoseconds: 15_000_000)
        taskA.cancel()

        let bEntries = await taskB.value
        _ = await taskA.value
        XCTAssertEqual(finder.fetchCount, 2, "Task A and Task B must have shared one in-flight fetch")
        XCTAssertEqual(finder.cancelledCount, 0, "Sibling waiter Task B must keep shared fetch alive")
        XCTAssertEqual(bEntries.map(\.path), ["/Users/lesir/CoalescedFinder"])

        // 3. Cancelling the ONLY waiter cancels the underlying provider fetch cleanly
        let soleTask = Task {
            await aggregator.refreshAllFolders(enabledKinds: [.finder], forceRefresh: true)
        }
        try? await Task.sleep(nanoseconds: 20_000_000)
        soleTask.cancel()
        _ = await soleTask.value
        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(finder.cancelledCount, 1, "Cancelling the last remaining waiter must cancel the shared provider fetch")
    }

    func testProviderAggregatorSmartDirtyAndTTLSkipVsForcedRefreshAndSystemEvents() async {
        let finder = MockFileManagerProvider(
            kind: .finder,
            entries: [FolderEntry(url: URL(fileURLWithPath: "/Users/lesir/FinderFresh"), source: .finder, isActive: true, rank: 0)]
        )
        let qspace = MockFileManagerProvider(
            kind: .qspace,
            entries: [FolderEntry(url: URL(fileURLWithPath: "/Users/lesir/QSpaceFresh"), source: .qspace, isActive: false, rank: 0)]
        )

        let clock = ManualClock()
        let defaultCenter = NotificationCenter()
        let wsCenter = NotificationCenter()
        let distCenter = NotificationCenter()

        let aggregator = ProviderAggregator(
            providers: [finder, qspace],
            cacheTTL: 1.0,
            freshRefreshWindow: 1.0,
            now: { clock.now() },
            notificationCenter: defaultCenter,
            workspaceNotificationCenter: wsCenter,
            distributedNotificationCenter: distCenter
        )

        // 1. Initial warm fetch clears dirty flags and records timestamps
        let initial = await aggregator.refreshAllFoldersStreaming(enabledKinds: [.finder, .qspace], forceRefresh: true)
        XCTAssertEqual(initial.map(\.path), ["/Users/lesir/FinderFresh", "/Users/lesir/QSpaceFresh"])
        XCTAssertEqual(finder.fetchCount, 1)
        XCTAssertEqual(qspace.fetchCount, 1)
        XCTAssertFalse(aggregator.dirtyProviderKinds.contains(.finder))
        XCTAssertFalse(aggregator.dirtyProviderKinds.contains(.qspace))
        XCTAssertNotNil(aggregator.lastRefreshedTimestamp(for: .finder))

        // 2. Clean & within < 1.0s: forceRefresh == false skips live AE burst completely (0 fetches!)
        clock.advance(by: 0.35)
        let skipped = await aggregator.refreshAllFoldersStreaming(enabledKinds: [.finder, .qspace], forceRefresh: false)
        XCTAssertEqual(skipped.map(\.path), ["/Users/lesir/FinderFresh", "/Users/lesir/QSpaceFresh"])
        XCTAssertEqual(finder.fetchCount, 1, "Clean fresh Finder must skip redundant live AE fetch")
        XCTAssertEqual(qspace.fetchCount, 1, "Clean fresh QSpace must skip redundant live AE fetch")

        // 3. forceRefresh == true still runs a live fetch even while clean & within < 1.0s
        _ = await aggregator.refreshAllFolders(enabledKinds: [.finder, .qspace], forceRefresh: true)
        XCTAssertEqual(finder.fetchCount, 2)
        XCTAssertEqual(qspace.fetchCount, 2)

        // 4. FileManagerAXWatcher event marks ONLY Finder dirty -> forceRefresh: false refreshes ONLY Finder!
        clock.advance(by: 0.2)
        defaultCenter.post(
            name: .fosFileManagerActivityDidOccur,
            object: nil,
            userInfo: [FileManagerAXWatcher.activityKindUserInfoKey: FileManagerKind.finder.rawValue]
        )
        XCTAssertTrue(aggregator.dirtyProviderKinds.contains(.finder))
        XCTAssertFalse(aggregator.dirtyProviderKinds.contains(.qspace))

        _ = await aggregator.refreshAllFoldersStreaming(enabledKinds: [.finder, .qspace], forceRefresh: false)
        XCTAssertEqual(finder.fetchCount, 3, "Dirty Finder must be queried live")
        XCTAssertEqual(qspace.fetchCount, 2, "Clean fresh sibling QSpace must be reused without live AE")

        // 5. NSWorkspace deactivate marks that specific provider dirty
        wsCenter.post(
            name: NSWorkspace.didDeactivateApplicationNotification,
            object: nil,
            userInfo: ["bundleIdentifier": QSpaceProvider.proBundleIdentifier]
        )
        XCTAssertTrue(aggregator.dirtyProviderKinds.contains(.qspace))
        XCTAssertFalse(aggregator.dirtyProviderKinds.contains(.finder))

        _ = await aggregator.refreshAllFolders(enabledKinds: [.finder, .qspace], forceRefresh: false)
        XCTAssertEqual(finder.fetchCount, 3)
        XCTAssertEqual(qspace.fetchCount, 3)

        // 6. System wake & screen unlock mark ALL providers dirty
        wsCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        XCTAssertTrue(aggregator.dirtyProviderKinds.contains(.finder))
        XCTAssertTrue(aggregator.dirtyProviderKinds.contains(.qspace))

        _ = await aggregator.refreshAllFolders(enabledKinds: [.finder, .qspace], forceRefresh: false)
        XCTAssertEqual(finder.fetchCount, 4)
        XCTAssertEqual(qspace.fetchCount, 4)

        distCenter.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        XCTAssertTrue(aggregator.dirtyProviderKinds.contains(.finder))
        XCTAssertTrue(aggregator.dirtyProviderKinds.contains(.qspace))

        _ = await aggregator.refreshAllFolders(enabledKinds: [.finder, .qspace], forceRefresh: false)
        XCTAssertEqual(finder.fetchCount, 5)
        XCTAssertEqual(qspace.fetchCount, 5)

        // 7. Advancing clock past 1.0s freshRefreshWindow expires clean cache
        clock.advance(by: 1.1)
        _ = await aggregator.refreshAllFoldersStreaming(enabledKinds: [.finder, .qspace], forceRefresh: false)
        XCTAssertEqual(finder.fetchCount, 6)
        XCTAssertEqual(qspace.fetchCount, 6)
    }

    func testAppleScriptExecutor300sAuthorizedTTLAndAutoInvalidationOnTerminateWakeUnlock() async throws {
        XCTAssertEqual(AppleScriptExecutor.defaultAuthorizedCacheTTL, 300.0)

        let finderID = FinderProvider.bundleIdentifier
        let qspaceID = QSpaceProvider.proBundleIdentifier
        let runningQuery = MockApplicationQuery(
            installed: [finderID, qspaceID],
            running: [
                finderID: [RunningAppInstance(bundleIdentifier: finderID, processIdentifier: 1001)],
                qspaceID: [RunningAppInstance(bundleIdentifier: qspaceID, processIdentifier: 1002)]
            ]
        )

        final class ProbeCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var counts: [String: Int] = [:]
            func record(_ id: String) { lock.withLock { counts[id, default: 0] += 1 } }
            func count(for id: String) -> Int { lock.withLock { counts[id, default: 0] } }
        }

        let probes = ProbeCounter()
        let clock = ManualClock()
        let wsCenter = NotificationCenter()
        let distCenter = NotificationCenter()

        let executor = AppleScriptExecutor(
            appQuery: runningQuery,
            consentPolicy: .neverPrompt,
            permissionCheckTimeout: 0.2,
            authorizedCacheTTL: AppleScriptExecutor.defaultAuthorizedCacheTTL,
            permissionProbe: { bundleID, _ in
                probes.record(bundleID)
                return noErr
            },
            now: { clock.now() },
            workspaceNotificationCenter: wsCenter,
            distributedNotificationCenter: distCenter
        )

        // 1. Seed authorization for Finder and QSpace
        try await executor.verifyAutomationAuthorized(for: finderID, timeout: 1.0)
        try await executor.verifyAutomationAuthorized(for: qspaceID, timeout: 1.0)
        XCTAssertEqual(probes.count(for: finderID), 1)
        XCTAssertEqual(probes.count(for: qspaceID), 1)

        // 2. Stays cached across 290s (< 300s TTL)
        clock.advance(by: 290.0)
        try await executor.verifyAutomationAuthorized(for: finderID, timeout: 1.0)
        try await executor.verifyAutomationAuthorized(for: qspaceID, timeout: 1.0)
        XCTAssertEqual(probes.count(for: finderID), 1)
        XCTAssertEqual(probes.count(for: qspaceID), 1)

        // 3. Target app terminate invalidates ONLY that bundle ID
        wsCenter.post(
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            userInfo: [AppleScriptExecutor.consentBundleIdentifierUserInfoKey: qspaceID]
        )
        try await executor.verifyAutomationAuthorized(for: finderID, timeout: 1.0)
        try await executor.verifyAutomationAuthorized(for: qspaceID, timeout: 1.0)
        XCTAssertEqual(probes.count(for: finderID), 1, "Unrelated Finder TCC cache must remain valid")
        XCTAssertEqual(probes.count(for: qspaceID), 2, "Terminated QSpace TCC cache must be invalidated immediately")

        // 4. Screen unlock invalidates ALL cached TCC entries immediately
        distCenter.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        try await executor.verifyAutomationAuthorized(for: finderID, timeout: 1.0)
        try await executor.verifyAutomationAuthorized(for: qspaceID, timeout: 1.0)
        XCTAssertEqual(probes.count(for: finderID), 2)
        XCTAssertEqual(probes.count(for: qspaceID), 3)

        // 5. System wake invalidates ALL cached TCC entries immediately
        wsCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        try await executor.verifyAutomationAuthorized(for: finderID, timeout: 1.0)
        XCTAssertEqual(probes.count(for: finderID), 3)

        // 6. Advancing past 300s TTL forces a fresh probe
        clock.advance(by: 305.0)
        try await executor.verifyAutomationAuthorized(for: finderID, timeout: 1.0)
        XCTAssertEqual(probes.count(for: finderID), 4)
    }

    @MainActor
    func testFileManagerAXWatcherEmitsDirtyNotificationAndResyncsAfterUnlock() async {
        final class CountingQuery: ApplicationQuerying, @unchecked Sendable {
            private let lock = NSLock()
            var queryCount = 0
            func isInstalled(bundleIdentifier: String) -> Bool { true }
            func runningInstances(bundleIdentifier: String) -> [RunningAppInstance] {
                lock.withLock { queryCount += 1 }
                return []
            }
        }

        let query = CountingQuery()
        var locked = true
        let defaultCenter = NotificationCenter()
        let wsCenter = NotificationCenter()
        let distCenter = NotificationCenter()

        let watcher = FileManagerAXWatcher(
            appQuery: query,
            debounceInterval: 0.2,
            minimumRefreshInterval: 0.2,
            screenLockChecker: { locked },
            notificationCenter: defaultCenter,
            workspaceNotificationCenter: wsCenter,
            distributedNotificationCenter: distCenter
        )
        defer { watcher.stop() }

        // 1. Syncing while locked skips querying/attaching observers
        watcher.syncWatchedApplications(
            enabledKinds: [.finder],
            isAccessibilityTrusted: true,
            onChange: {}
        )
        XCTAssertEqual(query.queryCount, 0, "Sync while locked must detach observers and skip attaching")

        // 2. Unlocking screen triggers automatic re-sync cleanly
        locked = false
        distCenter.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        try? await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertGreaterThan(query.queryCount, 0, "Unlock notification must auto re-sync FileManagerAXWatcher observers")

        // 3. Observed AX event emits .fosFileManagerActivityDidOccur immediately (prior to debounce)
        final class NotificationCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var _count = 0
            func increment() { lock.withLock { _count += 1 } }
            var count: Int { lock.withLock { _count } }
        }
        let activityNotifications = NotificationCounter()
        let token = defaultCenter.addObserver(
            forName: .fosFileManagerActivityDidOccur,
            object: nil,
            queue: nil
        ) { _ in
            activityNotifications.increment()
        }
        defer { defaultCenter.removeObserver(token) }

        watcher.handleObservedEvent(from: 9999)
        XCTAssertEqual(activityNotifications.count, 1, "AX event must post immediate dirty notification before debounce timer")
    }

    func testProviderAggregatorSmartFreshnessSkipsConfirmedEmptyAndRetriesTransientErrors() async {
        final class ScriptableDirectAE: DirectAppleEventQuerying, @unchecked Sendable {
            private let lock = NSLock()
            private var finderCallCount = 0
            private var qspaceCallCount = 0
            private var finderBehavior: @Sendable () throws -> DirectAEQueryResult<DirectFinderWindowRecord>
            private var qspaceBehavior: @Sendable () throws -> DirectAEQueryResult<DirectQSpaceFolderRecord>

            init(
                finder: @escaping @Sendable () throws -> DirectAEQueryResult<DirectFinderWindowRecord>,
                qspace: @escaping @Sendable () throws -> DirectAEQueryResult<DirectQSpaceFolderRecord>
            ) {
                self.finderBehavior = finder
                self.qspaceBehavior = qspace
            }

            func setFinder(_ handler: @escaping @Sendable () throws -> DirectAEQueryResult<DirectFinderWindowRecord>) {
                lock.withLock { finderBehavior = handler }
            }

            func counts() -> (finder: Int, qspace: Int) {
                lock.withLock { (finderCallCount, qspaceCallCount) }
            }

            func queryFinderWindows(timeout: TimeInterval) async throws -> [DirectFinderWindowRecord] {
                try await queryFinderWindowsResult(timeout: timeout).records
            }

            func queryQSpaceFolders(bundleIdentifier: String, timeout: TimeInterval) async throws -> [DirectQSpaceFolderRecord] {
                try await queryQSpaceFoldersResult(bundleIdentifier: bundleIdentifier, timeout: timeout).records
            }

            func queryFinderWindowsResult(timeout: TimeInterval) async throws -> DirectAEQueryResult<DirectFinderWindowRecord> {
                let handler = lock.withLock { () -> @Sendable () throws -> DirectAEQueryResult<DirectFinderWindowRecord> in
                    finderCallCount += 1
                    return finderBehavior
                }
                return try handler()
            }

            func queryQSpaceFoldersResult(bundleIdentifier: String, timeout: TimeInterval) async throws -> DirectAEQueryResult<DirectQSpaceFolderRecord> {
                let handler = lock.withLock { () -> @Sendable () throws -> DirectAEQueryResult<DirectQSpaceFolderRecord> in
                    qspaceCallCount += 1
                    return qspaceBehavior
                }
                return try handler()
            }
        }

        let runningQuery = MockApplicationQuery(
            installed: [FinderProvider.bundleIdentifier, QSpaceProvider.proBundleIdentifier],
            running: [
                FinderProvider.bundleIdentifier: [RunningAppInstance(bundleIdentifier: FinderProvider.bundleIdentifier, processIdentifier: 3001)],
                QSpaceProvider.proBundleIdentifier: [RunningAppInstance(bundleIdentifier: QSpaceProvider.proBundleIdentifier, processIdentifier: 3002)]
            ]
        )
        let forbiddenExecutor = MockAppleScriptExecutor { _, _, _, _ in
            XCTFail("osascript executor must not run when DirectAE is injected")
            return ""
        }
        let emptyAX = MockAXFolderReader()
        let directAE = ScriptableDirectAE(
            finder: { .confirmedEmpty },
            qspace: { .confirmedEmpty }
        )

        let finder = FinderProvider(executor: forbiddenExecutor, appQuery: runningQuery, axReader: emptyAX, fileSystem: PermissiveFileSystem(), directAEClient: directAE)
        let qspace = QSpaceProvider(executor: forbiddenExecutor, appQuery: runningQuery, axReader: emptyAX, fileSystem: PermissiveFileSystem(), directAEClient: directAE)

        let clock = ManualClock()
        let aggregator = ProviderAggregator(
            providers: [finder, qspace],
            cacheTTL: 1.0,
            freshRefreshWindow: 1.0,
            now: { clock.now() },
            notificationCenter: NotificationCenter(),
            workspaceNotificationCenter: nil,
            distributedNotificationCenter: nil
        )

        let favURL = URL(fileURLWithPath: "/Users/lesir/FavOnly", isDirectory: true)

        // 1. Both Finder and QSpace legitimately return .confirmedEmpty (0 open windows).
        let first = await aggregator.refreshAllFoldersStreaming(
            enabledKinds: [.finder, .qspace, .favorite],
            favorites: [favURL],
            forceRefresh: false
        )
        XCTAssertEqual(first.map(\.path), ["/Users/lesir/FavOnly"])
        XCTAssertEqual(directAE.counts().finder, 1)
        XCTAssertEqual(directAE.counts().qspace, 1)
        XCTAssertFalse(aggregator.dirtyProviderKinds.contains(.finder))
        XCTAssertFalse(aggregator.dirtyProviderKinds.contains(.qspace))

        // 2. Within < 1.0s while clean: forceRefresh: false MUST skip redundant live AEs even with 0 live folders!
        clock.advance(by: 0.3)
        let second = await aggregator.refreshAllFoldersStreaming(
            enabledKinds: [.finder, .qspace, .favorite],
            favorites: [favURL],
            forceRefresh: false
        )
        XCTAssertEqual(second.map(\.path), ["/Users/lesir/FavOnly"])
        XCTAssertEqual(directAE.counts().finder, 1, "Clean confirmed-empty Finder must skip redundant live AE")
        XCTAssertEqual(directAE.counts().qspace, 1, "Clean confirmed-empty QSpace must skip redundant live AE")

        // 3. Transient error (TCC requiresUserConsent + empty AX fallback) MUST leave provider dirty so next refresh retries!
        directAE.setFinder { throw AppleScriptError.requiresUserConsent(bundleIdentifier: FinderProvider.bundleIdentifier) }
        aggregator.markDirty(.finder)
        _ = await aggregator.refreshAllFoldersStreaming(
            enabledKinds: [.finder, .qspace, .favorite],
            favorites: [favURL],
            forceRefresh: false
        )
        XCTAssertEqual(directAE.counts().finder, 2)
        XCTAssertEqual(directAE.counts().qspace, 1, "Clean QSpace must still be skipped")
        XCTAssertTrue(aggregator.dirtyProviderKinds.contains(.finder), "Transient TCC/error empty completion must NOT mark Finder clean")

        // Next call within < 1.0s retries Finder live and picks up recovered folder immediately
        clock.advance(by: 0.1)
        directAE.setFinder { .records([DirectFinderWindowRecord(windowIndex: 1, rawLocation: "file:///Users/lesir/RecoveredFinder/")]) }
        let recovered = await aggregator.refreshAllFoldersStreaming(
            enabledKinds: [.finder, .qspace, .favorite],
            favorites: [favURL],
            forceRefresh: false
        )
        XCTAssertEqual(recovered.map(\.path), ["/Users/lesir/RecoveredFinder", "/Users/lesir/FavOnly"])
        XCTAssertEqual(directAE.counts().finder, 3)
        XCTAssertEqual(directAE.counts().qspace, 1)
        XCTAssertFalse(aggregator.dirtyProviderKinds.contains(.finder))
    }
}
