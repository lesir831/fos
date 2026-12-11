import AppKit
import ApplicationServices
import CoreServices
import Foundation

// MARK: - Direct CoreServices AppleEvent Records & Protocol

/// Raw Finder window record extracted via pure CoreServices AppleEvents (`NSAppleEventDescriptor.sendEvent`),
/// without loading `NSAppleScript`, `OpenScripting`, `AppleScript.component`, or `yara.framework`.
public struct DirectFinderWindowRecord: Equatable, Hashable, Sendable {
    public let windowIndex: Int
    public let rawLocation: String
    public let windowTitle: String?

    public init(windowIndex: Int, rawLocation: String, windowTitle: String? = nil) {
        self.windowIndex = windowIndex
        self.rawLocation = rawLocation
        self.windowTitle = windowTitle
    }
}

/// Raw QSpace / QSpace Pro folder record extracted via pure CoreServices AppleEvents.
public struct DirectQSpaceFolderRecord: Equatable, Hashable, Sendable {
    public let windowIndex: Int
    public let isActive: Bool
    public let role: String
    public let rawURL: String
    public let itemName: String?
    public let windowTitle: String?

    public init(
        windowIndex: Int,
        isActive: Bool,
        role: String,
        rawURL: String,
        itemName: String? = nil,
        windowTitle: String? = nil
    ) {
        self.windowIndex = windowIndex
        self.isActive = isActive
        self.role = role
        self.rawURL = rawURL
        self.itemName = itemName
        self.windowTitle = windowTitle
    }
}

/// Raw Bloom folder record extracted via pure CoreServices AppleEvents.
public struct DirectBloomFolderRecord: Equatable, Hashable, Sendable {
    public let windowIndex: Int
    public let isActive: Bool
    public let role: String
    public let rawLocation: String
    public let itemName: String?
    public let windowTitle: String?

    public init(
        windowIndex: Int,
        isActive: Bool,
        role: String,
        rawLocation: String,
        itemName: String? = nil,
        windowTitle: String? = nil
    ) {
        self.windowIndex = windowIndex
        self.isActive = isActive
        self.role = role
        self.rawLocation = rawLocation
        self.itemName = itemName
        self.windowTitle = windowTitle
    }
}

/// Structured result of a direct CoreServices AppleEvent query, distinguishing a definitively
/// empty target app (0 open windows or only intentionally filtered virtual/remote locations)
/// from an error requiring AXUIElement fallback.
public enum DirectAEQueryResult<Record: Equatable & Hashable & Sendable>: Equatable, Hashable, Sendable {
    /// Direct AppleEvents succeeded and definitively confirmed no local folder windows exist,
    /// so providers must NOT trigger expensive AXUIElement fallback traversal.
    case confirmedEmpty
    /// Direct AppleEvents succeeded and returned one or more raw folder records.
    case records([Record])

    public var records: [Record] {
        switch self {
        case .confirmedEmpty:
            return []
        case .records(let items):
            return items
        }
    }
}

/// Parsed four-char AppleEvent schema extracted directly from Bloom's `.sdef` XML without loading
/// OpenScripting (`NSAppleScript` / `yara.framework`).
public struct BloomSDEFSchema: Equatable, Hashable, Sendable {
    public let windowClass: OSType
    public let paneClass: OSType?
    public let tabClass: OSType?
    public let rootURLProperty: OSType?
    public let rootPathProperty: OSType?

    public init(
        windowClass: OSType = DirectAppleEventClient.fourCharCode("cwin"),
        paneClass: OSType? = nil,
        tabClass: OSType? = nil,
        rootURLProperty: OSType? = nil,
        rootPathProperty: OSType? = nil
    ) {
        self.windowClass = windowClass
        self.paneClass = paneClass
        self.tabClass = tabClass
        self.rootURLProperty = rootURLProperty
        self.rootPathProperty = rootPathProperty
    }

    public var hasLocationProperty: Bool {
        rootURLProperty != nil || rootPathProperty != nil
    }
}

/// Lightweight Foundation `XMLParser` extractor for Bloom's `.sdef` scripting dictionary.
public enum BloomSDEFParser {
    public static func parse(xmlData: Data) -> BloomSDEFSchema? {
        guard !xmlData.isEmpty else { return nil }
        let delegate = ParserDelegate()
        let parser = XMLParser(data: xmlData)
        parser.delegate = delegate
        guard parser.parse() else { return nil }
        return delegate.buildSchema()
    }

    public static func loadSchema(forAppBundleURL appURL: URL) -> BloomSDEFSchema? {
        let infoPlistURL = appURL.appendingPathComponent("Contents/Info.plist")
        let resourcesURL = appURL.appendingPathComponent("Contents/Resources", isDirectory: true)

        var candidateURLs: [URL] = []
        if let dict = NSDictionary(contentsOf: infoPlistURL) as? [String: Any],
           let sdefName = dict["OSAScriptingDefinition"] as? String,
           !sdefName.isEmpty {
            candidateURLs.append(resourcesURL.appendingPathComponent(sdefName))
        }

        if candidateURLs.isEmpty,
           let contents = try? FileManager.default.contentsOfDirectory(
               at: resourcesURL,
               includingPropertiesForKeys: nil,
               options: [.skipsHiddenFiles]
           ) {
            for item in contents where item.pathExtension.lowercased() == "sdef" {
                candidateURLs.append(item)
            }
        }

        for url in candidateURLs {
            if let data = try? Data(contentsOf: url),
               let schema = parse(xmlData: data) {
                return schema
            }
        }
        return nil
    }

    private final class ParserDelegate: NSObject, XMLParserDelegate {
        private var currentSuiteIsStandard = false
        private var currentClassName: String?
        private var currentClassCode: OSType?
        private var currentClassHasLocationProp = false

        private var standardWindowCode: OSType?
        private var bloomWindowCode: OSType?
        private var paneCode: OSType?
        private var tabCode: OSType?
        private var rootURLCode: OSType?
        private var rootPathCode: OSType?

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let tag = elementName.lowercased()
            let name = attributeDict["name"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let lowerName = name.lowercased()
            let rawCode = attributeDict["code"] ?? ""

            switch tag {
            case "suite":
                currentSuiteIsStandard = lowerName.contains("standard")
            case "class":
                let code = Self.parseFourCharCode(rawCode)
                currentClassName = lowerName
                currentClassCode = code
                currentClassHasLocationProp = false
                if let code {
                    if lowerName == "window" {
                        if currentSuiteIsStandard {
                            standardWindowCode = standardWindowCode ?? code
                        } else {
                            bloomWindowCode = code
                        }
                    } else if lowerName == "pane" {
                        paneCode = code
                    } else if lowerName == "tab" {
                        tabCode = code
                    }
                }
            case "class-extension":
                let extendsName = (attributeDict["extends"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                currentClassName = extendsName
                currentClassCode = nil
                currentClassHasLocationProp = false
            case "property":
                guard let code = Self.parseFourCharCode(rawCode) else { return }
                if lowerName == "rooturl" || lowerName == "root url" {
                    rootURLCode = code
                    currentClassHasLocationProp = true
                } else if lowerName == "rootpath" || lowerName == "root path" {
                    rootPathCode = code
                    currentClassHasLocationProp = true
                }
            default:
                break
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let tag = elementName.lowercased()
            if tag == "class" || tag == "class-extension" {
                if currentClassName == "window",
                   currentClassHasLocationProp,
                   let code = currentClassCode {
                    bloomWindowCode = code
                }
                currentClassName = nil
                currentClassCode = nil
                currentClassHasLocationProp = false
            } else if tag == "suite" {
                currentSuiteIsStandard = false
            }
        }

        func buildSchema() -> BloomSDEFSchema? {
            guard rootURLCode != nil || rootPathCode != nil else {
                return nil
            }
            let resolvedWindow = bloomWindowCode ?? standardWindowCode ?? DirectAppleEventClient.fourCharCode("cwin")
            return BloomSDEFSchema(
                windowClass: resolvedWindow,
                paneClass: paneCode,
                tabClass: tabCode,
                rootURLProperty: rootURLCode,
                rootPathProperty: rootPathCode
            )
        }

        private static func parseFourCharCode(_ raw: String) -> OSType? {
            let utf8 = Array(raw.utf8)
            guard utf8.count == 4 else { return nil }
            var result: OSType = 0
            for byte in utf8 {
                result = (result << 8) | OSType(byte)
            }
            return result
        }
    }
}

/// Pure CoreServices AppleEvent client for querying running file managers directly without
/// instantiating `NSAppleScript` or loading macOS OpenScripting / YARA (~45 MB dirty RAM savings).
public protocol DirectAppleEventQuerying: Sendable {
    func queryFinderWindows(timeout: TimeInterval) async throws -> [DirectFinderWindowRecord]
    func queryQSpaceFolders(bundleIdentifier: String, timeout: TimeInterval) async throws -> [DirectQSpaceFolderRecord]
    func queryFinderWindowsResult(timeout: TimeInterval) async throws -> DirectAEQueryResult<DirectFinderWindowRecord>
    func queryQSpaceFoldersResult(bundleIdentifier: String, timeout: TimeInterval) async throws -> DirectAEQueryResult<DirectQSpaceFolderRecord>
    func queryBloomFoldersResult(timeout: TimeInterval) async throws -> DirectAEQueryResult<DirectBloomFolderRecord>?
}

public extension DirectAppleEventQuerying {
    func queryFinderWindowsResult(timeout: TimeInterval) async throws -> DirectAEQueryResult<DirectFinderWindowRecord> {
        let records = try await queryFinderWindows(timeout: timeout)
        return records.isEmpty ? .confirmedEmpty : .records(records)
    }

    func queryQSpaceFoldersResult(
        bundleIdentifier: String,
        timeout: TimeInterval
    ) async throws -> DirectAEQueryResult<DirectQSpaceFolderRecord> {
        let records = try await queryQSpaceFolders(bundleIdentifier: bundleIdentifier, timeout: timeout)
        return records.isEmpty ? .confirmedEmpty : .records(records)
    }

    func queryBloomFoldersResult(timeout: TimeInterval) async throws -> DirectAEQueryResult<DirectBloomFolderRecord>? {
        nil
    }
}

// MARK: - Production Pure-CoreServices AppleEvent Client

/// Thread-safe, zero-OSA AppleEvent query client using `NSAppleEventDescriptor.sendEvent(options:timeout:)`.
///
/// Architectural guarantees:
/// - **Zero OpenScripting / `yara.framework` footprint**: talks directly over CoreServices `AE.framework`
///   (already mapped by AppKit at 0 KB extra RAM), eliminating the ~45 MB dirty heap caused by in-process
///   `NSAppleScript` (`AppleScript.component` -> `XprotectFramework` -> `yara`).
/// - **Process-wide `AESendMessage` serialization**: all CoreServices AppleEvents dispatch through a
///   single serial GCD queue (keeping TCC `authorizer` outside), eliminating `AE.framework`'s
///   process-global Mach reply-port collision (~503ms stall observed when Finder and QSpace issue
///   concurrent `AESendMessage` calls) while keeping sequential multi-provider latency ~5–7ms total
///   and avoiding extra worker-thread malloc magazines.
/// - **Cooperative per-AE cancellation**: checks cancellation before every `sendGet` / `sendCount` so
///   aborted refreshes immediately release the serial AE queue.
/// - **Minimal AE round-trips**:
///   - Finder: 1 AE (`URL of target of every Finder window`) -> `.confirmedEmpty` on empty list / `-1728`.
///   - QSpace: 3 AEs (`PanE.RtIt.UlSr`, `AtPn.RtIt.UlSr`, `QsTb.RtIt.UlSr`), dropping unused `pnam`/`PanE.ID`.
///   - Bloom: dynamic SDEF XML code discovery + batch AEs, falling back to `osascript` only if unavailable.
public final class DirectAppleEventClient: DirectAppleEventQuerying, @unchecked Sendable {
    public static let shared = DirectAppleEventClient()

    private enum AECode {
        // Standard & Finder SDEF four-char codes (verified against Finder.sdef)
        static let finderWindow = fourCharCode("brow")
        static let target = fourCharCode("fvtg")
        static let url = fourCharCode("pURL")
        static let name = fourCharCode("pnam")
        static let index = fourCharCode("pidx")
        static let objectClass = fourCharCode("pcls")
        static let desktopObject = fourCharCode("cdsk")
        static let trashObject = fourCharCode("ctrs")
        static let computerObject = fourCharCode("ccmp")
        static let missingValue = fourCharCode("msng")

        // QSpace SDEF four-char codes (verified live against QSpace Pro v5.0.2 QSpace.sdef)
        static let qspaceWindow = fourCharCode("WinD")
        static let qspaceActivatedPane = fourCharCode("AtPn")
        static let qspacePane = fourCharCode("PanE")
        static let qspaceTab = fourCharCode("QsTb")
        static let qspaceRootItem = fourCharCode("RtIt")
        static let qspaceURLString = fourCharCode("UlSr")
        static let idProperty = fourCharCode("ID  ")
    }

    internal enum SendOutcome: @unchecked Sendable {
        case descriptor(NSAppleEventDescriptor?)
        case aeError(Int, String)
    }

    internal typealias RawEventSender = @Sendable (
        _ event: NSAppleEventDescriptor,
        _ bundleIdentifier: String,
        _ timeout: TimeInterval
    ) throws -> SendOutcome

    /// Process-wide serial queue guarding real `AESendMessage` calls so two threads never contend
    /// on CoreServices `AE.framework`'s global Mach reply port (~503ms collision stall).
    private static let processWideAEQueue = DispatchQueue(
        label: "net.lesir.fos.direct-ae.serial",
        qos: .userInitiated
    )

    private let aeSerialQueue: DispatchQueue
    private let timerQueue: DispatchQueue
    private let appQuery: any ApplicationQuerying
    private let authorizer: @Sendable (String, TimeInterval) async throws -> Void
    private let cacheInvalidator: @Sendable (String) -> Void
    private let runningStateInvalidator: @Sendable (String) -> Void
    private let customEventSender: RawEventSender?
    private let bloomSchemaLoader: @Sendable () -> BloomSDEFSchema?

    private let bloomSchemaLock = NSLock()
    private var cachedBloomSchemaLoaded = false
    private var cachedBloomSchema: BloomSDEFSchema?

    public init(
        appQuery: any ApplicationQuerying = SystemApplicationQuery.shared,
        authorizer: (@Sendable (String, TimeInterval) async throws -> Void)? = nil,
        cacheInvalidator: (@Sendable (String) -> Void)? = nil
    ) {
        self.appQuery = appQuery
        self.authorizer = authorizer ?? { bundleID, timeout in
            try await AppleScriptExecutor.shared.verifyAutomationAuthorized(
                for: bundleID,
                timeout: timeout
            )
        }
        self.cacheInvalidator = cacheInvalidator ?? { bundleID in
            AppleScriptExecutor.shared.invalidateAuthorizationCache(for: bundleID)
        }
        self.runningStateInvalidator = { bundleID in
            RunningAppStateCache.shared.invalidate(bundleIdentifier: bundleID)
        }
        self.customEventSender = nil
        self.bloomSchemaLoader = Self.defaultBloomSchemaLoader
        self.aeSerialQueue = Self.processWideAEQueue
        self.timerQueue = DispatchQueue(
            label: "net.lesir.fos.direct-ae.timer",
            qos: .userInitiated
        )
    }

    internal init(
        appQuery: any ApplicationQuerying = SystemApplicationQuery.shared,
        authorizer: (@Sendable (String, TimeInterval) async throws -> Void)? = nil,
        cacheInvalidator: (@Sendable (String) -> Void)? = nil,
        runningStateInvalidator: @escaping @Sendable (String) -> Void = { _ in },
        eventSender: RawEventSender? = nil,
        bloomSchemaLoader: (@Sendable () -> BloomSDEFSchema?)? = nil
    ) {
        self.appQuery = appQuery
        self.authorizer = authorizer ?? { _, _ in }
        self.cacheInvalidator = cacheInvalidator ?? { _ in }
        self.runningStateInvalidator = runningStateInvalidator
        self.customEventSender = eventSender
        self.bloomSchemaLoader = bloomSchemaLoader ?? Self.defaultBloomSchemaLoader
        self.aeSerialQueue = eventSender == nil
            ? Self.processWideAEQueue
            : DispatchQueue(label: "net.lesir.fos.direct-ae.serial.test", qos: .userInitiated)
        self.timerQueue = DispatchQueue(
            label: "net.lesir.fos.direct-ae.timer",
            qos: .userInitiated
        )
    }

    private static func defaultBloomSchemaLoader() -> BloomSDEFSchema? {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: BloomProvider.bundleIdentifier) else {
            return nil
        }
        return BloomSDEFParser.loadSchema(forAppBundleURL: appURL)
    }

    private func resolvedBloomSchema() -> BloomSDEFSchema? {
        let lookup: (loaded: Bool, schema: BloomSDEFSchema?) = bloomSchemaLock.withLock {
            (cachedBloomSchemaLoaded, cachedBloomSchema)
        }
        if lookup.loaded {
            return lookup.schema
        }
        let loaded = bloomSchemaLoader()
        bloomSchemaLock.withLock {
            cachedBloomSchema = loaded
            cachedBloomSchemaLoaded = true
        }
        return loaded
    }

    // MARK: - Four-Char Code & Object Specifier Builders

    /// Encodes a 4-character ASCII AppleEvent code (e.g. `"WinD"`, `"pURL"`, `"ID  "`) into an `OSType`.
    public static func fourCharCode(_ code: String) -> OSType {
        var result: OSType = 0
        for byte in code.utf8.prefix(4) {
            result = (result << 8) | OSType(byte)
        }
        return result
    }

    private static func makeObjectSpecifier(
        desiredClass: OSType,
        container: NSAppleEventDescriptor?,
        keyForm: OSType,
        keyData: NSAppleEventDescriptor
    ) -> NSAppleEventDescriptor {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(
            NSAppleEventDescriptor(typeCode: desiredClass),
            forKeyword: AEKeyword(keyAEDesiredClass)
        )
        record.setDescriptor(
            container ?? NSAppleEventDescriptor.null(),
            forKeyword: AEKeyword(keyAEContainer)
        )
        record.setDescriptor(
            NSAppleEventDescriptor(enumCode: keyForm),
            forKeyword: AEKeyword(keyAEKeyForm)
        )
        record.setDescriptor(keyData, forKeyword: AEKeyword(keyAEKeyData))
        return record.coerce(toDescriptorType: DescType(typeObjectSpecifier)) ?? record
    }

    private static func makeAllElements(
        desiredClass: OSType,
        container: NSAppleEventDescriptor? = nil
    ) -> NSAppleEventDescriptor {
        var ordinal: OSType = OSType(kAEAll)
        let keyData = withUnsafeBytes(of: &ordinal) { buffer in
            NSAppleEventDescriptor(
                descriptorType: DescType(typeAbsoluteOrdinal),
                bytes: buffer.baseAddress,
                length: buffer.count
            ) ?? NSAppleEventDescriptor.null()
        }
        return makeObjectSpecifier(
            desiredClass: desiredClass,
            container: container,
            keyForm: OSType(formAbsolutePosition),
            keyData: keyData
        )
    }

    private static func makeIndexedElement(
        desiredClass: OSType,
        index: Int,
        container: NSAppleEventDescriptor? = nil
    ) -> NSAppleEventDescriptor {
        makeObjectSpecifier(
            desiredClass: desiredClass,
            container: container,
            keyForm: OSType(formAbsolutePosition),
            keyData: NSAppleEventDescriptor(int32: Int32(index))
        )
    }

    private static func makeProperty(
        _ propertyCode: OSType,
        of container: NSAppleEventDescriptor?
    ) -> NSAppleEventDescriptor {
        makeObjectSpecifier(
            desiredClass: OSType(cProperty),
            container: container,
            keyForm: OSType(formPropertyID),
            keyData: NSAppleEventDescriptor(typeCode: propertyCode)
        )
    }

    // MARK: - Direct Finder Query (1-AE Fast Path)

    public func queryFinderWindows(timeout: TimeInterval) async throws -> [DirectFinderWindowRecord] {
        try await queryFinderWindowsResult(timeout: timeout).records
    }

    public func queryFinderWindowsResult(
        timeout: TimeInterval
    ) async throws -> DirectAEQueryResult<DirectFinderWindowRecord> {
        let bundleID = FinderProvider.bundleIdentifier
        let effectiveTimeout = max(0.05, timeout)

        if Task.isCancelled {
            throw AppleScriptError.cancelled
        }
        try await authorizer(bundleID, effectiveTimeout)
        if Task.isCancelled {
            throw AppleScriptError.cancelled
        }

        return try await runWithTimeout(bundleIdentifier: bundleID, timeout: effectiveTimeout) { [weak self] isCancelled in
            guard let self else { throw AppleScriptError.cancelled }
            guard !isCancelled() else { throw AppleScriptError.cancelled }
            guard self.appQuery.isRunning(bundleIdentifier: bundleID) else {
                throw AppleScriptError.applicationNotRunning(bundleIdentifier: bundleID)
            }
            return try self.fetchFinderWindowsSync(timeout: effectiveTimeout, isCancelled: isCancelled)
        }
    }

    private func fetchFinderWindowsSync(
        timeout: TimeInterval,
        isCancelled: () -> Bool
    ) throws -> DirectAEQueryResult<DirectFinderWindowRecord> {
        let bundleID = FinderProvider.bundleIdentifier
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
        let allWindows = Self.makeAllElements(desiredClass: AECode.finderWindow)

        // 1. 1-AE Fast Path: query `URL of target of every Finder window` directly.
        //    - Finder emits windows in front-to-back index order (1...N).
        //    - Desktop returns `file:///.../Desktop/`; Trash/Computer return `""`; 0 windows returns
        //      an empty AEList or `errAENoSuchObject` (-1728) -> `.confirmedEmpty` in 1 AE with 0 count AE & 0 AX fallback!
        let batchURLsOutcome = try sendGet(
            target: target,
            bundleIdentifier: bundleID,
            specifier: Self.makeProperty(AECode.url, of: Self.makeProperty(AECode.target, of: allWindows)),
            timeout: timeout,
            isCancelled: isCancelled
        )

        switch batchURLsOutcome {
        case .descriptor(let urlsDesc):
            guard let urlsDesc else {
                return .confirmedEmpty
            }
            if urlsDesc.descriptorType == DescType(typeAEList) && urlsDesc.numberOfItems == 0 {
                return .confirmedEmpty
            }
            let urls = Self.extractStringList(urlsDesc)
            var records: [DirectFinderWindowRecord] = []
            records.reserveCapacity(urls.count)
            for (idx, rawURL) in urls.enumerated() {
                guard !rawURL.isEmpty else { continue }
                records.append(DirectFinderWindowRecord(windowIndex: idx + 1, rawLocation: rawURL, windowTitle: nil))
            }
            return records.isEmpty ? .confirmedEmpty : .records(records)

        case .aeError(let code, _):
            if code == Int(errAENoSuchObject) {
                return .confirmedEmpty
            }
        }

        // 2. Resilient per-window fallback (only when batch AE threw an unexpected non-fatal error).
        let winCount = try sendCount(
            target: target,
            bundleIdentifier: bundleID,
            objectClass: AECode.finderWindow,
            container: nil,
            timeout: timeout,
            isCancelled: isCancelled
        )
        if winCount <= 0 {
            return .confirmedEmpty
        }

        var records: [DirectFinderWindowRecord] = []
        records.reserveCapacity(winCount)

        for i in 1...winCount {
            if isCancelled() {
                throw AppleScriptError.cancelled
            }
            let winSpec = Self.makeIndexedElement(desiredClass: AECode.finderWindow, index: i)
            let targetSpec = Self.makeProperty(AECode.target, of: winSpec)

            let classOutcome = try sendGet(
                target: target,
                bundleIdentifier: bundleID,
                specifier: Self.makeProperty(AECode.objectClass, of: targetSpec),
                timeout: timeout,
                isCancelled: isCancelled
            )
            var rawLocation = ""
            if case .descriptor(let classDesc) = classOutcome, let clsCode = classDesc?.typeCodeValue {
                if clsCode == AECode.trashObject || clsCode == AECode.computerObject {
                    continue
                }
                if clsCode == AECode.desktopObject {
                    rawLocation = "~/Desktop"
                }
            }

            if rawLocation.isEmpty {
                let urlOutcome = try sendGet(
                    target: target,
                    bundleIdentifier: bundleID,
                    specifier: Self.makeProperty(AECode.url, of: targetSpec),
                    timeout: timeout,
                    isCancelled: isCancelled
                )
                if case .descriptor(let urlDesc) = urlOutcome {
                    rawLocation = Self.descriptorStringValue(urlDesc)
                }
            }

            if rawLocation.isEmpty {
                let fileURLOutcome = try sendGet(
                    target: target,
                    bundleIdentifier: bundleID,
                    specifier: targetSpec,
                    requestedType: DescType(typeFileURL),
                    timeout: timeout,
                    isCancelled: isCancelled
                )
                if case .descriptor(let fileURLDesc) = fileURLOutcome {
                    rawLocation = Self.descriptorStringValue(fileURLDesc)
                }
            }

            guard !rawLocation.isEmpty else { continue }
            records.append(DirectFinderWindowRecord(windowIndex: i, rawLocation: rawLocation, windowTitle: nil))
        }

        return records.isEmpty ? .confirmedEmpty : .records(records)
    }

    // MARK: - Direct QSpace / QSpace Pro Query (3-AE Fast Path)

    public func queryQSpaceFolders(
        bundleIdentifier: String,
        timeout: TimeInterval
    ) async throws -> [DirectQSpaceFolderRecord] {
        try await queryQSpaceFoldersResult(bundleIdentifier: bundleIdentifier, timeout: timeout).records
    }

    public func queryQSpaceFoldersResult(
        bundleIdentifier: String,
        timeout: TimeInterval
    ) async throws -> DirectAEQueryResult<DirectQSpaceFolderRecord> {
        let effectiveTimeout = max(0.05, timeout)

        if Task.isCancelled {
            throw AppleScriptError.cancelled
        }
        try await authorizer(bundleIdentifier, effectiveTimeout)
        if Task.isCancelled {
            throw AppleScriptError.cancelled
        }

        return try await runWithTimeout(bundleIdentifier: bundleIdentifier, timeout: effectiveTimeout) { [weak self] isCancelled in
            guard let self else { throw AppleScriptError.cancelled }
            guard !isCancelled() else { throw AppleScriptError.cancelled }
            guard self.appQuery.isRunning(bundleIdentifier: bundleIdentifier) else {
                throw AppleScriptError.applicationNotRunning(bundleIdentifier: bundleIdentifier)
            }
            return try self.fetchQSpaceFoldersSync(
                bundleIdentifier: bundleIdentifier,
                timeout: effectiveTimeout,
                isCancelled: isCancelled
            )
        }
    }

    private func fetchQSpaceFoldersSync(
        bundleIdentifier: String,
        timeout: TimeInterval,
        isCancelled: () -> Bool
    ) throws -> DirectAEQueryResult<DirectQSpaceFolderRecord> {
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleIdentifier)
        let allWins = Self.makeAllElements(desiredClass: AECode.qspaceWindow)
        let allPanes = Self.makeAllElements(desiredClass: AECode.qspacePane, container: allWins)
        let allTabs = Self.makeAllElements(desiredClass: AECode.qspaceTab, container: allPanes)

        // 1. 3-AE Fast Path (drops unused `pnam` windowTitle & `PanE.ID`):
        //    AE #1: `UlSr of RtIt of every PanE of every WinD`
        let paneURLsOutcome = try sendGet(
            target: target,
            bundleIdentifier: bundleIdentifier,
            specifier: Self.makeProperty(AECode.qspaceURLString, of: Self.makeProperty(AECode.qspaceRootItem, of: allPanes)),
            timeout: timeout,
            isCancelled: isCancelled
        )

        switch paneURLsOutcome {
        case .aeError(let code, _):
            if code == Int(errAENoSuchObject) {
                return .confirmedEmpty
            }

        case .descriptor(let paneURLsDesc):
            guard let paneURLsDesc else {
                return .confirmedEmpty
            }
            if paneURLsDesc.descriptorType == DescType(typeAEList) && paneURLsDesc.numberOfItems == 0 {
                return .confirmedEmpty
            }

            let paneURLsByWin = Self.extractNestedStringList(paneURLsDesc)
            if paneURLsByWin.isEmpty {
                return .confirmedEmpty
            }

            // AE #2: `UlSr of RtIt of AtPn of every WinD`
            let activePaneURLsOutcome = try sendGet(
                target: target,
                bundleIdentifier: bundleIdentifier,
                specifier: Self.makeProperty(
                    AECode.qspaceURLString,
                    of: Self.makeProperty(AECode.qspaceRootItem, of: Self.makeProperty(AECode.qspaceActivatedPane, of: allWins))
                ),
                timeout: timeout,
                isCancelled: isCancelled
            )
            let activePaneURLs: [String]
            if case .descriptor(let apDesc) = activePaneURLsOutcome {
                activePaneURLs = Self.extractStringList(apDesc)
            } else {
                activePaneURLs = []
            }

            // AE #3: `UlSr of RtIt of every QsTb of every PanE of every WinD`
            let tabURLsOutcome = try sendGet(
                target: target,
                bundleIdentifier: bundleIdentifier,
                specifier: Self.makeProperty(AECode.qspaceURLString, of: Self.makeProperty(AECode.qspaceRootItem, of: allTabs)),
                timeout: timeout,
                isCancelled: isCancelled
            )
            let tabURLsByWin: [[[String]]]
            if case .descriptor(let tabDesc) = tabURLsOutcome {
                tabURLsByWin = Self.extractTripleNestedStringList(tabDesc)
            } else {
                tabURLsByWin = []
            }

            let batchRecords = Self.assembleQSpaceFastBatchRecords(
                activePaneURLs: activePaneURLs,
                paneURLsByWin: paneURLsByWin,
                tabURLsByWin: tabURLsByWin
            )
            if !batchRecords.isEmpty {
                return .records(batchRecords)
            }
            // All panes/tabs returned empty strings (e.g. virtual-only workspace); check window-level fallback.
            return try fetchQSpacePerWindowFallback(
                target: target,
                bundleIdentifier: bundleIdentifier,
                winCount: paneURLsByWin.count,
                timeout: timeout,
                isCancelled: isCancelled
            )
        }

        // 2. Resilient per-window / per-pane fallback if a virtual pane broke batch evaluation.
        let winCount = try sendCount(
            target: target,
            bundleIdentifier: bundleIdentifier,
            objectClass: AECode.qspaceWindow,
            container: nil,
            timeout: timeout,
            isCancelled: isCancelled
        )
        if winCount <= 0 {
            return .confirmedEmpty
        }

        return try fetchQSpacePerWindowFallback(
            target: target,
            bundleIdentifier: bundleIdentifier,
            winCount: winCount,
            timeout: timeout,
            isCancelled: isCancelled
        )
    }

    private func fetchQSpacePerWindowFallback(
        target: NSAppleEventDescriptor,
        bundleIdentifier: String,
        winCount: Int,
        timeout: TimeInterval,
        isCancelled: () -> Bool
    ) throws -> DirectAEQueryResult<DirectQSpaceFolderRecord> {
        var records: [DirectQSpaceFolderRecord] = []

        for wIdx in 1...winCount {
            if isCancelled() {
                throw AppleScriptError.cancelled
            }
            let winSpec = Self.makeIndexedElement(desiredClass: AECode.qspaceWindow, index: wIdx)

            var activePaneURL = ""
            let apOutcome = try sendGet(
                target: target,
                bundleIdentifier: bundleIdentifier,
                specifier: Self.makeProperty(
                    AECode.qspaceURLString,
                    of: Self.makeProperty(AECode.qspaceRootItem, of: Self.makeProperty(AECode.qspaceActivatedPane, of: winSpec))
                ),
                timeout: timeout,
                isCancelled: isCancelled
            )
            if case .descriptor(let apDesc) = apOutcome {
                activePaneURL = Self.descriptorStringValue(apDesc)
            }

            let pCount = try sendCount(
                target: target,
                bundleIdentifier: bundleIdentifier,
                objectClass: AECode.qspacePane,
                container: winSpec,
                timeout: timeout,
                isCancelled: isCancelled
            )

            var emittedActive = false
            if pCount > 0 {
                for pIdx in 1...pCount {
                    if isCancelled() {
                        throw AppleScriptError.cancelled
                    }
                    let paneSpec = Self.makeIndexedElement(desiredClass: AECode.qspacePane, index: pIdx, container: winSpec)

                    var paneURL = ""
                    let pURLOutcome = try sendGet(
                        target: target,
                        bundleIdentifier: bundleIdentifier,
                        specifier: Self.makeProperty(AECode.qspaceURLString, of: Self.makeProperty(AECode.qspaceRootItem, of: paneSpec)),
                        timeout: timeout,
                        isCancelled: isCancelled
                    )
                    if case .descriptor(let pURLDesc) = pURLOutcome {
                        paneURL = Self.descriptorStringValue(pURLDesc)
                    }

                    let isActivePane = !emittedActive && ((!activePaneURL.isEmpty && paneURL == activePaneURL) || (activePaneURL.isEmpty && pIdx == 1))
                    if !paneURL.isEmpty {
                        if isActivePane {
                            emittedActive = true
                            records.append(DirectQSpaceFolderRecord(
                                windowIndex: wIdx,
                                isActive: wIdx == 1,
                                role: "active_pane",
                                rawURL: paneURL,
                                itemName: nil,
                                windowTitle: nil
                            ))
                        } else {
                            records.append(DirectQSpaceFolderRecord(
                                windowIndex: wIdx,
                                isActive: false,
                                role: "pane",
                                rawURL: paneURL,
                                itemName: nil,
                                windowTitle: nil
                            ))
                        }
                    }

                    let tabsSpec = Self.makeAllElements(desiredClass: AECode.qspaceTab, container: paneSpec)
                    let tabOutcome = try sendGet(
                        target: target,
                        bundleIdentifier: bundleIdentifier,
                        specifier: Self.makeProperty(AECode.qspaceURLString, of: Self.makeProperty(AECode.qspaceRootItem, of: tabsSpec)),
                        timeout: timeout,
                        isCancelled: isCancelled
                    )
                    if case .descriptor(let tDesc) = tabOutcome {
                        let roleTag = isActivePane ? "active_pane_tab" : "pane_tab"
                        for tabURL in Self.extractStringList(tDesc) where !tabURL.isEmpty {
                            records.append(DirectQSpaceFolderRecord(
                                windowIndex: wIdx,
                                isActive: false,
                                role: roleTag,
                                rawURL: tabURL,
                                itemName: nil,
                                windowTitle: nil
                            ))
                        }
                    }
                }
            }

            if !emittedActive {
                var wURL = activePaneURL
                if wURL.isEmpty {
                    let wURLOutcome = try sendGet(
                        target: target,
                        bundleIdentifier: bundleIdentifier,
                        specifier: Self.makeProperty(AECode.qspaceURLString, of: Self.makeProperty(AECode.qspaceRootItem, of: winSpec)),
                        timeout: timeout,
                        isCancelled: isCancelled
                    )
                    if case .descriptor(let wURLDesc) = wURLOutcome {
                        wURL = Self.descriptorStringValue(wURLDesc)
                    }
                }
                if !wURL.isEmpty {
                    records.append(DirectQSpaceFolderRecord(
                        windowIndex: wIdx,
                        isActive: wIdx == 1,
                        role: "window",
                        rawURL: wURL,
                        itemName: nil,
                        windowTitle: nil
                    ))
                }
            }
        }

        return records.isEmpty ? .confirmedEmpty : .records(records)
    }

    // MARK: - Direct Bloom Query (Zero-OSA SDEF-Driven Fast Path)

    public func queryBloomFoldersResult(
        timeout: TimeInterval
    ) async throws -> DirectAEQueryResult<DirectBloomFolderRecord>? {
        let bundleID = BloomProvider.bundleIdentifier
        let effectiveTimeout = max(0.05, timeout)

        if Task.isCancelled {
            throw AppleScriptError.cancelled
        }
        guard let schema = resolvedBloomSchema(), schema.hasLocationProperty else {
            return nil
        }
        try await authorizer(bundleID, effectiveTimeout)
        if Task.isCancelled {
            throw AppleScriptError.cancelled
        }

        return try await runWithTimeout(bundleIdentifier: bundleID, timeout: effectiveTimeout) { [weak self] isCancelled in
            guard let self else { throw AppleScriptError.cancelled }
            guard !isCancelled() else { throw AppleScriptError.cancelled }
            guard self.appQuery.isRunning(bundleIdentifier: bundleID) else {
                throw AppleScriptError.applicationNotRunning(bundleIdentifier: bundleID)
            }
            return try self.fetchBloomFoldersSync(
                schema: schema,
                timeout: effectiveTimeout,
                isCancelled: isCancelled
            )
        }
    }

    private func fetchBloomFoldersSync(
        schema: BloomSDEFSchema,
        timeout: TimeInterval,
        isCancelled: () -> Bool
    ) throws -> DirectAEQueryResult<DirectBloomFolderRecord>? {
        let bundleID = BloomProvider.bundleIdentifier
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
        let allWins = Self.makeAllElements(desiredClass: schema.windowClass)
        let propOrder = [schema.rootURLProperty, schema.rootPathProperty].compactMap { $0 }
        guard let primaryProp = propOrder.first else {
            return nil
        }

        // 1. Query window locations in 1 batch AE.
        var winOutcome = try sendGet(
            target: target,
            bundleIdentifier: bundleID,
            specifier: Self.makeProperty(primaryProp, of: allWins),
            timeout: timeout,
            isCancelled: isCancelled
        )
        if case .aeError(let code, _) = winOutcome,
           code != Int(errAENoSuchObject),
           propOrder.count > 1 {
            winOutcome = try sendGet(
                target: target,
                bundleIdentifier: bundleID,
                specifier: Self.makeProperty(propOrder[1], of: allWins),
                timeout: timeout,
                isCancelled: isCancelled
            )
        }

        let windowLocations: [String]
        switch winOutcome {
        case .aeError(let code, _):
            if code == Int(errAENoSuchObject) {
                return .confirmedEmpty
            }
            // Bloom's scripting bridge rejected batch specifier; return nil so BloomProvider falls back cleanly.
            return nil

        case .descriptor(let desc):
            guard let desc else {
                return .confirmedEmpty
            }
            if desc.descriptorType == DescType(typeAEList) && desc.numberOfItems == 0 {
                return .confirmedEmpty
            }
            windowLocations = Self.extractStringList(desc)
            if windowLocations.isEmpty {
                return .confirmedEmpty
            }
        }

        // 2. Optional batch panes (`every pane of every window`).
        var paneLocationsByWin: [[String]] = []
        if let paneClass = schema.paneClass {
            let allPanes = Self.makeAllElements(desiredClass: paneClass, container: allWins)
            let paneOutcome = try sendGet(
                target: target,
                bundleIdentifier: bundleID,
                specifier: Self.makeProperty(primaryProp, of: allPanes),
                timeout: timeout,
                isCancelled: isCancelled
            )
            if case .descriptor(let paneDesc) = paneOutcome {
                paneLocationsByWin = Self.extractNestedStringList(paneDesc)
            }
        }

        // 3. Optional batch tabs (`every tab of every window`) & tab panes (`every pane of every tab of every window`).
        var tabLocationsByWin: [[String]] = []
        var tabPaneLocationsByWin: [[[String]]] = []
        if let tabClass = schema.tabClass {
            let allTabs = Self.makeAllElements(desiredClass: tabClass, container: allWins)
            let tabOutcome = try sendGet(
                target: target,
                bundleIdentifier: bundleID,
                specifier: Self.makeProperty(primaryProp, of: allTabs),
                timeout: timeout,
                isCancelled: isCancelled
            )
            if case .descriptor(let tabDesc) = tabOutcome {
                tabLocationsByWin = Self.extractNestedStringList(tabDesc)
            }

            if let paneClass = schema.paneClass {
                let allTabPanes = Self.makeAllElements(desiredClass: paneClass, container: allTabs)
                let tabPaneOutcome = try sendGet(
                    target: target,
                    bundleIdentifier: bundleID,
                    specifier: Self.makeProperty(primaryProp, of: allTabPanes),
                    timeout: timeout,
                    isCancelled: isCancelled
                )
                if case .descriptor(let tpDesc) = tabPaneOutcome {
                    tabPaneLocationsByWin = Self.extractTripleNestedStringList(tpDesc)
                }
            }
        }

        let records = Self.assembleBloomBatchRecords(
            windowLocations: windowLocations,
            paneLocationsByWin: paneLocationsByWin,
            tabLocationsByWin: tabLocationsByWin,
            tabPaneLocationsByWin: tabPaneLocationsByWin
        )
        return records.isEmpty ? .confirmedEmpty : .records(records)
    }

    // MARK: - Pure Assembly Helpers (Unit-Testable)

    /// 3-AE fast-path assembly matching QSpace active pane by URL without requiring `pnam` or `PanE.ID`.
    internal static func assembleQSpaceFastBatchRecords(
        activePaneURLs: [String],
        paneURLsByWin: [[String]],
        tabURLsByWin: [[[String]]]
    ) -> [DirectQSpaceFolderRecord] {
        let winCount = paneURLsByWin.count
        guard winCount > 0 else { return [] }
        var records: [DirectQSpaceFolderRecord] = []

        for wIdx in 0..<winCount {
            let windowNumber = wIdx + 1
            let apURL = wIdx < activePaneURLs.count ? activePaneURLs[wIdx] : ""
            let pURLs = paneURLsByWin[wIdx]

            let matchedActiveIdx: Int? = {
                if !apURL.isEmpty, let found = pURLs.firstIndex(of: apURL) {
                    return found
                }
                if apURL.isEmpty, let firstNonEmpty = pURLs.firstIndex(where: { !$0.isEmpty }) {
                    return firstNonEmpty
                }
                return nil
            }()

            if matchedActiveIdx == nil, !apURL.isEmpty {
                records.append(DirectQSpaceFolderRecord(
                    windowIndex: windowNumber,
                    isActive: windowNumber == 1,
                    role: "active_pane",
                    rawURL: apURL,
                    itemName: nil,
                    windowTitle: nil
                ))
            }

            for pIdx in 0..<pURLs.count {
                let pURL = pURLs[pIdx]
                guard !pURL.isEmpty else { continue }
                let isActivePane = (matchedActiveIdx == pIdx)
                records.append(DirectQSpaceFolderRecord(
                    windowIndex: windowNumber,
                    isActive: isActivePane && (windowNumber == 1),
                    role: isActivePane ? "active_pane" : "pane",
                    rawURL: pURL,
                    itemName: nil,
                    windowTitle: nil
                ))
            }

            if wIdx < tabURLsByWin.count {
                let tabsByPane = tabURLsByWin[wIdx]
                let effectiveActiveTabPaneIdx = matchedActiveIdx ?? 0
                for pIdx in 0..<tabsByPane.count {
                    let roleTag = (pIdx == effectiveActiveTabPaneIdx) ? "active_pane_tab" : "pane_tab"
                    for tabURL in tabsByPane[pIdx] where !tabURL.isEmpty {
                        records.append(DirectQSpaceFolderRecord(
                            windowIndex: windowNumber,
                            isActive: false,
                            role: roleTag,
                            rawURL: tabURL,
                            itemName: nil,
                            windowTitle: nil
                        ))
                    }
                }
            }
        }

        return records
    }

    internal static func assembleQSpaceBatchRecords(
        winCount: Int,
        winNames: [String],
        activePaneIDs: [String],
        paneIDsByWin: [[String]],
        paneURLsByWin: [[String]],
        tabURLsByWin: [[[String]]]
    ) -> [DirectQSpaceFolderRecord] {
        guard winCount > 0 else { return [] }
        var records: [DirectQSpaceFolderRecord] = []

        for wIdx in 0..<winCount {
            let windowNumber = wIdx + 1
            let wName: String? = (wIdx < winNames.count && !winNames[wIdx].isEmpty) ? winNames[wIdx] : nil
            let apID = wIdx < activePaneIDs.count ? activePaneIDs[wIdx] : ""
            let pIDs = wIdx < paneIDsByWin.count ? paneIDsByWin[wIdx] : []
            let pURLs = wIdx < paneURLsByWin.count ? paneURLsByWin[wIdx] : []

            for pIdx in 0..<pURLs.count {
                let pURL = pURLs[pIdx]
                guard !pURL.isEmpty else { continue }
                let pID = pIdx < pIDs.count ? pIDs[pIdx] : ""
                let isActivePane = (!apID.isEmpty && pID == apID) || (apID.isEmpty && pIdx == 0)
                if isActivePane {
                    records.append(DirectQSpaceFolderRecord(
                        windowIndex: windowNumber,
                        isActive: windowNumber == 1,
                        role: "active_pane",
                        rawURL: pURL,
                        itemName: nil,
                        windowTitle: wName
                    ))
                } else {
                    records.append(DirectQSpaceFolderRecord(
                        windowIndex: windowNumber,
                        isActive: false,
                        role: "pane",
                        rawURL: pURL,
                        itemName: nil,
                        windowTitle: wName
                    ))
                }
            }

            if wIdx < tabURLsByWin.count {
                let tabsByPane = tabURLsByWin[wIdx]
                for pIdx in 0..<tabsByPane.count {
                    let pID = pIdx < pIDs.count ? pIDs[pIdx] : ""
                    let isActivePane = (!apID.isEmpty && pID == apID) || (apID.isEmpty && pIdx == 0)
                    let roleTag = isActivePane ? "active_pane_tab" : "pane_tab"
                    for tabURL in tabsByPane[pIdx] where !tabURL.isEmpty {
                        records.append(DirectQSpaceFolderRecord(
                            windowIndex: windowNumber,
                            isActive: false,
                            role: roleTag,
                            rawURL: tabURL,
                            itemName: nil,
                            windowTitle: wName
                        ))
                    }
                }
            }
        }

        return records
    }

    internal static func assembleBloomBatchRecords(
        windowLocations: [String],
        paneLocationsByWin: [[String]] = [],
        tabLocationsByWin: [[String]] = [],
        tabPaneLocationsByWin: [[[String]]] = []
    ) -> [DirectBloomFolderRecord] {
        let winCount = max(windowLocations.count, paneLocationsByWin.count, tabLocationsByWin.count, tabPaneLocationsByWin.count)
        guard winCount > 0 else { return [] }
        var records: [DirectBloomFolderRecord] = []

        for wIdx in 0..<winCount {
            let windowNumber = wIdx + 1
            if wIdx < windowLocations.count, !windowLocations[wIdx].isEmpty {
                records.append(DirectBloomFolderRecord(
                    windowIndex: windowNumber,
                    isActive: windowNumber == 1,
                    role: "window",
                    rawLocation: windowLocations[wIdx],
                    itemName: nil,
                    windowTitle: nil
                ))
            }
            if wIdx < paneLocationsByWin.count {
                for loc in paneLocationsByWin[wIdx] where !loc.isEmpty {
                    records.append(DirectBloomFolderRecord(
                        windowIndex: windowNumber,
                        isActive: false,
                        role: "pane",
                        rawLocation: loc,
                        itemName: nil,
                        windowTitle: nil
                    ))
                }
            }
            if wIdx < tabLocationsByWin.count {
                for loc in tabLocationsByWin[wIdx] where !loc.isEmpty {
                    records.append(DirectBloomFolderRecord(
                        windowIndex: windowNumber,
                        isActive: false,
                        role: "tab",
                        rawLocation: loc,
                        itemName: nil,
                        windowTitle: nil
                    ))
                }
            }
            if wIdx < tabPaneLocationsByWin.count {
                for tabPanes in tabPaneLocationsByWin[wIdx] {
                    for loc in tabPanes where !loc.isEmpty {
                        records.append(DirectBloomFolderRecord(
                            windowIndex: windowNumber,
                            isActive: false,
                            role: "tab_pane",
                            rawLocation: loc,
                            itemName: nil,
                            windowTitle: nil
                        ))
                    }
                }
            }
        }

        return records
    }

    // MARK: - Low-Level AppleEvent Transport

    private func sendGet(
        target: NSAppleEventDescriptor,
        bundleIdentifier: String,
        specifier: NSAppleEventDescriptor,
        requestedType: DescType? = nil,
        timeout: TimeInterval,
        isCancelled: () -> Bool
    ) throws -> SendOutcome {
        if isCancelled() || Task.isCancelled {
            throw AppleScriptError.cancelled
        }
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kAECoreSuite),
            eventID: AEEventID(kAEGetData),
            targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setParam(specifier, forKeyword: AEKeyword(keyDirectObject))
        if let requestedType {
            event.setParam(NSAppleEventDescriptor(typeCode: requestedType), forKeyword: AEKeyword(keyAERequestedType))
        }
        return try dispatchAppleEvent(event, bundleIdentifier: bundleIdentifier, timeout: timeout, isCancelled: isCancelled)
    }

    private func sendCount(
        target: NSAppleEventDescriptor,
        bundleIdentifier: String,
        objectClass: OSType,
        container: NSAppleEventDescriptor?,
        timeout: TimeInterval,
        isCancelled: () -> Bool
    ) throws -> Int {
        if isCancelled() || Task.isCancelled {
            throw AppleScriptError.cancelled
        }
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kAECoreSuite),
            eventID: AEEventID(kAECountElements),
            targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setParam(container ?? NSAppleEventDescriptor.null(), forKeyword: AEKeyword(keyDirectObject))
        event.setParam(NSAppleEventDescriptor(typeCode: objectClass), forKeyword: AEKeyword(keyAEObjectClass))

        let outcome = try dispatchAppleEvent(event, bundleIdentifier: bundleIdentifier, timeout: timeout, isCancelled: isCancelled)
        if case .descriptor(let desc) = outcome, let desc {
            return max(0, Int(desc.int32Value))
        }
        return 0
    }

    private func dispatchAppleEvent(
        _ event: NSAppleEventDescriptor,
        bundleIdentifier: String,
        timeout: TimeInterval,
        isCancelled: () -> Bool
    ) throws -> SendOutcome {
        if isCancelled() || Task.isCancelled {
            throw AppleScriptError.cancelled
        }
        if let customEventSender {
            let outcome = try customEventSender(event, bundleIdentifier, timeout)
            if case .aeError(let code, let msg) = outcome,
               let fatalError = mapFatalAEError(code: code, message: msg, bundleIdentifier: bundleIdentifier, timeout: timeout) {
                throw fatalError
            }
            return outcome
        }

        do {
            let reply = try event.sendEvent(options: [.waitForReply, .neverInteract], timeout: timeout)
            if let errNum = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorNumber))?.int32Value,
               errNum != 0 {
                let code = Int(errNum)
                let msg = reply.paramDescriptor(forKeyword: AEKeyword(keyErrorString))?.stringValue ?? ""
                if let fatalError = mapFatalAEError(code: code, message: msg, bundleIdentifier: bundleIdentifier, timeout: timeout) {
                    throw fatalError
                }
                return .aeError(code, msg)
            }
            return .descriptor(reply.paramDescriptor(forKeyword: AEKeyword(keyDirectObject)))
        } catch let error as AppleScriptError {
            throw error
        } catch {
            let nsError = error as NSError
            let code = nsError.code
            if let fatalError = mapFatalAEError(
                code: code,
                message: nsError.localizedDescription,
                bundleIdentifier: bundleIdentifier,
                timeout: timeout
            ) {
                throw fatalError
            }
            return .aeError(code, nsError.localizedDescription)
        }
    }

    private func mapFatalAEError(
        code: Int,
        message: String,
        bundleIdentifier: String,
        timeout: TimeInterval
    ) -> AppleScriptError? {
        switch code {
        case Int(errAEEventNotPermitted): // -1743
            cacheInvalidator(bundleIdentifier)
            return .permissionDenied(bundleIdentifier: bundleIdentifier)
        case Int(errAEEventWouldRequireUserConsent): // -1744
            cacheInvalidator(bundleIdentifier)
            return .requiresUserConsent(bundleIdentifier: bundleIdentifier)
        case Int(procNotFound): // -600
            cacheInvalidator(bundleIdentifier)
            runningStateInvalidator(bundleIdentifier)
            return .applicationNotRunning(bundleIdentifier: bundleIdentifier)
        case Int(errAETimeout): // -1712
            return .timedOut(bundleIdentifier: bundleIdentifier, timeout: timeout)
        default:
            return nil
        }
    }

    // MARK: - Descriptor Decoding Helpers

    private static func descriptorStringValue(_ descriptor: NSAppleEventDescriptor?) -> String {
        guard let descriptor else { return "" }
        let type = descriptor.descriptorType
        if type == DescType(typeNull) {
            return ""
        }
        if type == DescType(typeType), descriptor.typeCodeValue == AECode.missingValue {
            return ""
        }
        if type == DescType(typeFileURL) {
            if let urlStr = String(data: descriptor.data, encoding: .utf8), !urlStr.isEmpty {
                return urlStr.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        guard let str = descriptor.stringValue else { return "" }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased() == "missing value" {
            return ""
        }
        return trimmed
    }

    private static func extractStringList(_ descriptor: NSAppleEventDescriptor?) -> [String] {
        guard let descriptor else { return [] }
        if descriptor.descriptorType == DescType(typeAEList) {
            let count = descriptor.numberOfItems
            guard count > 0 else { return [] }
            var result: [String] = []
            result.reserveCapacity(count)
            for i in 1...count {
                result.append(descriptorStringValue(descriptor.atIndex(i)))
            }
            return result
        }
        let single = descriptorStringValue(descriptor)
        return single.isEmpty ? [] : [single]
    }

    private static func extractIntList(_ descriptor: NSAppleEventDescriptor?) -> [Int] {
        guard let descriptor else { return [] }
        if descriptor.descriptorType == DescType(typeAEList) {
            let count = descriptor.numberOfItems
            guard count > 0 else { return [] }
            var result: [Int] = []
            result.reserveCapacity(count)
            for i in 1...count {
                result.append(Int(descriptor.atIndex(i)?.int32Value ?? 0))
            }
            return result
        }
        return [Int(descriptor.int32Value)]
    }

    private static func extractNestedStringList(_ descriptor: NSAppleEventDescriptor?) -> [[String]] {
        guard let descriptor else { return [] }
        guard descriptor.descriptorType == DescType(typeAEList) else {
            let single = descriptorStringValue(descriptor)
            return single.isEmpty ? [] : [[single]]
        }
        let outerCount = descriptor.numberOfItems
        guard outerCount > 0 else { return [] }
        var outer: [[String]] = []
        outer.reserveCapacity(outerCount)
        for i in 1...outerCount {
            outer.append(extractStringList(descriptor.atIndex(i)))
        }
        return outer
    }

    private static func extractTripleNestedStringList(_ descriptor: NSAppleEventDescriptor?) -> [[[String]]] {
        guard let descriptor, descriptor.descriptorType == DescType(typeAEList) else { return [] }
        let outerCount = descriptor.numberOfItems
        guard outerCount > 0 else { return [] }
        var outer: [[[String]]] = []
        outer.reserveCapacity(outerCount)
        for i in 1...outerCount {
            outer.append(extractNestedStringList(descriptor.atIndex(i)))
        }
        return outer
    }

    // MARK: - Process-Wide Serialized Bounded Execution with Autoreleasepool

    private func runWithTimeout<T: Sendable>(
        bundleIdentifier: String,
        timeout: TimeInterval,
        work: @escaping @Sendable (_ isCancelled: () -> Bool) throws -> T
    ) async throws -> T {
        let box = DirectAEOneShotBox<Result<T, Error>>()
        let targetQueue = aeSerialQueue

        let outcome: Result<T, Error> = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let timer = DispatchSource.makeTimerSource(queue: timerQueue)
                timer.schedule(deadline: .now() + timeout)
                timer.setEventHandler {
                    box.resume(with: .failure(AppleScriptError.timedOut(bundleIdentifier: bundleIdentifier, timeout: timeout)))
                }

                guard box.install(continuation: continuation, timer: timer) else {
                    timer.cancel()
                    return
                }
                timer.resume()

                targetQueue.async {
                    autoreleasepool {
                        guard !box.isFinished else { return }
                        do {
                            let value = try work({ box.isFinished })
                            box.resume(with: .success(value))
                        } catch {
                            box.resume(with: .failure(error))
                        }
                    }
                }
            }
        } onCancel: {
            box.resume(with: .failure(AppleScriptError.cancelled))
        }

        return try outcome.get()
    }
}

private final class DirectAEOneShotBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private var timer: DispatchSourceTimer?
    private var completed = false
    private var pendingValue: Value?

    var isFinished: Bool {
        lock.withLock { completed }
    }

    func install(
        continuation: CheckedContinuation<Value, Never>,
        timer: DispatchSourceTimer
    ) -> Bool {
        let immediateValue: Value? = lock.withLock {
            if let pending = pendingValue {
                completed = true
                return pending
            }
            self.continuation = continuation
            self.timer = timer
            return nil
        }
        if let immediateValue {
            continuation.resume(returning: immediateValue)
            return false
        }
        return true
    }

    func resume(with value: Value) {
        let (cont, activeTimer): (CheckedContinuation<Value, Never>?, DispatchSourceTimer?) = lock.withLock {
            guard !completed else { return (nil, nil) }
            completed = true
            guard let cont = continuation else {
                pendingValue = value
                return (nil, nil)
            }
            continuation = nil
            let t = timer
            timer = nil
            return (cont, t)
        }
        activeTimer?.cancel()
        cont?.resume(returning: value)
    }
}
