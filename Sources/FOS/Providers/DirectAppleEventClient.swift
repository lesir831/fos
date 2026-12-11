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

/// Pure CoreServices AppleEvent client for querying running file managers directly without
/// instantiating `NSAppleScript` or loading macOS OpenScripting / YARA (~45 MB dirty RAM savings).
public protocol DirectAppleEventQuerying: Sendable {
    func queryFinderWindows(timeout: TimeInterval) async throws -> [DirectFinderWindowRecord]
    func queryQSpaceFolders(bundleIdentifier: String, timeout: TimeInterval) async throws -> [DirectQSpaceFolderRecord]
}

// MARK: - Production Pure-CoreServices AppleEvent Client

/// Thread-safe, zero-OSA AppleEvent query client using `NSAppleEventDescriptor.sendEvent(options:timeout:)`.
///
/// Architectural guarantees:
/// - **Zero OpenScripting / `yara.framework` footprint**: talks directly over CoreServices `AE.framework`
///   (already mapped by AppKit at 0 KB extra RAM), eliminating the ~45 MB dirty heap caused by in-process
///   `NSAppleScript` (`AppleScript.component` -> `XprotectFramework` -> `yara`).
/// - **Shared TCC & running-app guard**: delegates Automation permission preflight and serialized consent
///   prompting to `AppleScriptExecutor.verifyAutomationAuthorized(for:timeout:)` so closed apps are never
///   launched and TCC prompts behave identically across providers.
/// - **Deterministic memory drainage**: every AppleEvent IPC cycle runs on an off-pool GCD queue wrapped
///   in `autoreleasepool { ... }` with strict timeout and Swift `Task` cancellation.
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

    private enum SendOutcome {
        case descriptor(NSAppleEventDescriptor?)
        case aeError(Int, String)
    }

    private let ioQueue: DispatchQueue
    private let timerQueue: DispatchQueue
    private let appQuery: any ApplicationQuerying
    private let authorizer: @Sendable (String, TimeInterval) async throws -> Void
    private let cacheInvalidator: @Sendable (String) -> Void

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
        self.ioQueue = DispatchQueue(
            label: "net.lesir.fos.direct-ae.io",
            qos: .userInitiated,
            attributes: .concurrent
        )
        self.timerQueue = DispatchQueue(
            label: "net.lesir.fos.direct-ae.timer",
            qos: .userInitiated
        )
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

    // MARK: - Direct Finder Query

    public func queryFinderWindows(timeout: TimeInterval) async throws -> [DirectFinderWindowRecord] {
        let bundleID = FinderProvider.bundleIdentifier
        let effectiveTimeout = max(0.05, timeout)

        if Task.isCancelled {
            throw AppleScriptError.cancelled
        }
        try await authorizer(bundleID, effectiveTimeout)
        if Task.isCancelled {
            throw AppleScriptError.cancelled
        }

        return try await runWithTimeout(bundleIdentifier: bundleID, timeout: effectiveTimeout) { [weak self] in
            guard let self else { throw AppleScriptError.cancelled }
            guard self.appQuery.isRunning(bundleIdentifier: bundleID) else {
                throw AppleScriptError.applicationNotRunning(bundleIdentifier: bundleID)
            }
            return try self.fetchFinderWindowsSync(timeout: effectiveTimeout)
        }
    }

    private func fetchFinderWindowsSync(timeout: TimeInterval) throws -> [DirectFinderWindowRecord] {
        let bundleID = FinderProvider.bundleIdentifier
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleID)
        let allWindows = Self.makeAllElements(desiredClass: AECode.finderWindow)

        // 1. Check window names first: if 0 Finder windows exist, return immediately in 1 AE (< 1ms).
        let namesOutcome = try sendGet(
            target: target,
            bundleIdentifier: bundleID,
            specifier: Self.makeProperty(AECode.name, of: allWindows),
            timeout: timeout
        )
        let winNames: [String]
        switch namesOutcome {
        case .descriptor(let desc):
            winNames = Self.extractStringList(desc)
        case .aeError(let code, _):
            if code == Int(errAENoSuchObject) {
                return []
            }
            winNames = []
        }

        let winCount: Int
        if !winNames.isEmpty {
            winCount = winNames.count
        } else {
            winCount = try sendCount(
                target: target,
                bundleIdentifier: bundleID,
                objectClass: AECode.finderWindow,
                container: nil,
                timeout: timeout
            )
            if winCount <= 0 {
                return []
            }
        }

        // 2. Fast batch path: read `URL of target of every Finder window` + `index of every Finder window`.
        let batchURLsOutcome = try sendGet(
            target: target,
            bundleIdentifier: bundleID,
            specifier: Self.makeProperty(AECode.url, of: Self.makeProperty(AECode.target, of: allWindows)),
            timeout: timeout
        )
        if case .descriptor(let urlsDesc) = batchURLsOutcome {
            let urls = Self.extractStringList(urlsDesc)
            if urls.count == winCount {
                let indicesOutcome = try? sendGet(
                    target: target,
                    bundleIdentifier: bundleID,
                    specifier: Self.makeProperty(AECode.index, of: allWindows),
                    timeout: timeout
                )
                let indices: [Int]
                if case .descriptor(let idxDesc) = indicesOutcome {
                    indices = Self.extractIntList(idxDesc)
                } else {
                    indices = []
                }

                var records: [DirectFinderWindowRecord] = []
                records.reserveCapacity(winCount)
                for i in 0..<winCount {
                    let rawURL = urls[i]
                    guard !rawURL.isEmpty else { continue }
                    let wIdx = i < indices.count ? indices[i] : (i + 1)
                    let title = (i < winNames.count && !winNames[i].isEmpty) ? winNames[i] : nil
                    records.append(DirectFinderWindowRecord(windowIndex: wIdx, rawLocation: rawURL, windowTitle: title))
                }
                return records
            }
        }

        // 3. Resilient per-window fallback (handles mixed windows containing Desktop, Trash, Computer, or Recents).
        var records: [DirectFinderWindowRecord] = []
        records.reserveCapacity(winCount)

        for i in 1...winCount {
            let winSpec = Self.makeIndexedElement(desiredClass: AECode.finderWindow, index: i)
            let targetSpec = Self.makeProperty(AECode.target, of: winSpec)

            let classOutcome = try? sendGet(
                target: target,
                bundleIdentifier: bundleID,
                specifier: Self.makeProperty(AECode.objectClass, of: targetSpec),
                timeout: timeout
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
                if case .descriptor(let urlDesc) = try? sendGet(
                    target: target,
                    bundleIdentifier: bundleID,
                    specifier: Self.makeProperty(AECode.url, of: targetSpec),
                    timeout: timeout
                ) {
                    rawLocation = Self.descriptorStringValue(urlDesc)
                }
            }

            if rawLocation.isEmpty {
                if case .descriptor(let fileURLDesc) = try? sendGet(
                    target: target,
                    bundleIdentifier: bundleID,
                    specifier: targetSpec,
                    requestedType: DescType(typeFileURL),
                    timeout: timeout
                ) {
                    rawLocation = Self.descriptorStringValue(fileURLDesc)
                }
            }

            guard !rawLocation.isEmpty else { continue }

            var wIdx = i
            if case .descriptor(let idxDesc) = try? sendGet(
                target: target,
                bundleIdentifier: bundleID,
                specifier: Self.makeProperty(AECode.index, of: winSpec),
                timeout: timeout
            ), let idxDesc {
                let parsed = Int(idxDesc.int32Value)
                if parsed > 0 { wIdx = parsed }
            }

            var wTitle: String? = (i - 1 < winNames.count && !winNames[i - 1].isEmpty) ? winNames[i - 1] : nil
            if wTitle == nil,
               case .descriptor(let nameDesc) = try? sendGet(
                target: target,
                bundleIdentifier: bundleID,
                specifier: Self.makeProperty(AECode.name, of: winSpec),
                timeout: timeout
               ) {
                let candidate = Self.descriptorStringValue(nameDesc)
                if !candidate.isEmpty {
                    wTitle = candidate
                }
            }

            records.append(DirectFinderWindowRecord(windowIndex: wIdx, rawLocation: rawLocation, windowTitle: wTitle))
        }

        return records
    }

    // MARK: - Direct QSpace / QSpace Pro Query

    public func queryQSpaceFolders(
        bundleIdentifier: String,
        timeout: TimeInterval
    ) async throws -> [DirectQSpaceFolderRecord] {
        let effectiveTimeout = max(0.05, timeout)

        if Task.isCancelled {
            throw AppleScriptError.cancelled
        }
        try await authorizer(bundleIdentifier, effectiveTimeout)
        if Task.isCancelled {
            throw AppleScriptError.cancelled
        }

        return try await runWithTimeout(bundleIdentifier: bundleIdentifier, timeout: effectiveTimeout) { [weak self] in
            guard let self else { throw AppleScriptError.cancelled }
            guard self.appQuery.isRunning(bundleIdentifier: bundleIdentifier) else {
                throw AppleScriptError.applicationNotRunning(bundleIdentifier: bundleIdentifier)
            }
            return try self.fetchQSpaceFoldersSync(bundleIdentifier: bundleIdentifier, timeout: effectiveTimeout)
        }
    }

    private func fetchQSpaceFoldersSync(
        bundleIdentifier: String,
        timeout: TimeInterval
    ) throws -> [DirectQSpaceFolderRecord] {
        let target = NSAppleEventDescriptor(bundleIdentifier: bundleIdentifier)
        let allWins = Self.makeAllElements(desiredClass: AECode.qspaceWindow)

        // 1. Fetch window names; if empty, check exact WinD count.
        let namesOutcome = try sendGet(
            target: target,
            bundleIdentifier: bundleIdentifier,
            specifier: Self.makeProperty(AECode.name, of: allWins),
            timeout: timeout
        )
        let winNames: [String]
        switch namesOutcome {
        case .descriptor(let desc):
            winNames = Self.extractStringList(desc)
        case .aeError(let code, _):
            if code == Int(errAENoSuchObject) {
                return []
            }
            winNames = []
        }

        let winCount: Int
        if !winNames.isEmpty {
            winCount = winNames.count
        } else {
            winCount = try sendCount(
                target: target,
                bundleIdentifier: bundleIdentifier,
                objectClass: AECode.qspaceWindow,
                container: nil,
                timeout: timeout
            )
            if winCount <= 0 {
                return []
            }
        }

        // 2. Fast batch path: 4 AppleEvents for all windows, panes, and tabs (~7ms warm).
        let allPanes = Self.makeAllElements(desiredClass: AECode.qspacePane, container: allWins)
        let allTabs = Self.makeAllElements(desiredClass: AECode.qspaceTab, container: allPanes)

        let activePaneIDsOutcome = try? sendGet(
            target: target,
            bundleIdentifier: bundleIdentifier,
            specifier: Self.makeProperty(AECode.idProperty, of: Self.makeProperty(AECode.qspaceActivatedPane, of: allWins)),
            timeout: timeout
        )
        let paneIDsOutcome = try sendGet(
            target: target,
            bundleIdentifier: bundleIdentifier,
            specifier: Self.makeProperty(AECode.idProperty, of: allPanes),
            timeout: timeout
        )
        let paneURLsOutcome = try sendGet(
            target: target,
            bundleIdentifier: bundleIdentifier,
            specifier: Self.makeProperty(AECode.qspaceURLString, of: Self.makeProperty(AECode.qspaceRootItem, of: allPanes)),
            timeout: timeout
        )

        if case .descriptor(let paneIDsDesc) = paneIDsOutcome,
           case .descriptor(let paneURLsDesc) = paneURLsOutcome {
            let activePaneIDs: [String]
            if case .descriptor(let apDesc) = activePaneIDsOutcome {
                activePaneIDs = Self.extractStringList(apDesc)
            } else {
                activePaneIDs = []
            }

            let paneIDsByWin = Self.extractNestedStringList(paneIDsDesc)
            let paneURLsByWin = Self.extractNestedStringList(paneURLsDesc)

            let tabURLsByWin: [[[String]]]
            if case .descriptor(let tabDesc) = try? sendGet(
                target: target,
                bundleIdentifier: bundleIdentifier,
                specifier: Self.makeProperty(AECode.qspaceURLString, of: Self.makeProperty(AECode.qspaceRootItem, of: allTabs)),
                timeout: timeout
            ) {
                tabURLsByWin = Self.extractTripleNestedStringList(tabDesc)
            } else {
                tabURLsByWin = []
            }

            let batchRecords = Self.assembleQSpaceBatchRecords(
                winCount: winCount,
                winNames: winNames,
                activePaneIDs: activePaneIDs,
                paneIDsByWin: paneIDsByWin,
                paneURLsByWin: paneURLsByWin,
                tabURLsByWin: tabURLsByWin
            )
            if !batchRecords.isEmpty {
                return batchRecords
            }
        }

        // 3. Resilient per-window / per-pane fallback if any virtual pane caused the batch query to fail.
        return try fetchQSpacePerWindowFallback(
            target: target,
            bundleIdentifier: bundleIdentifier,
            winCount: winCount,
            winNames: winNames,
            timeout: timeout
        )
    }

    private func fetchQSpacePerWindowFallback(
        target: NSAppleEventDescriptor,
        bundleIdentifier: String,
        winCount: Int,
        winNames: [String],
        timeout: TimeInterval
    ) throws -> [DirectQSpaceFolderRecord] {
        var records: [DirectQSpaceFolderRecord] = []

        for wIdx in 1...winCount {
            let winSpec = Self.makeIndexedElement(desiredClass: AECode.qspaceWindow, index: wIdx)
            let wName: String? = (wIdx - 1 < winNames.count && !winNames[wIdx - 1].isEmpty) ? winNames[wIdx - 1] : nil

            var activePaneID = ""
            if case .descriptor(let apDesc) = try? sendGet(
                target: target,
                bundleIdentifier: bundleIdentifier,
                specifier: Self.makeProperty(AECode.idProperty, of: Self.makeProperty(AECode.qspaceActivatedPane, of: winSpec)),
                timeout: timeout
            ) {
                activePaneID = Self.descriptorStringValue(apDesc)
            }

            let pCount = (try? sendCount(
                target: target,
                bundleIdentifier: bundleIdentifier,
                objectClass: AECode.qspacePane,
                container: winSpec,
                timeout: timeout
            )) ?? 0

            var emittedActive = false
            if pCount > 0 {
                for pIdx in 1...pCount {
                    let paneSpec = Self.makeIndexedElement(desiredClass: AECode.qspacePane, index: pIdx, container: winSpec)

                    var paneID = ""
                    if case .descriptor(let pidDesc) = try? sendGet(
                        target: target,
                        bundleIdentifier: bundleIdentifier,
                        specifier: Self.makeProperty(AECode.idProperty, of: paneSpec),
                        timeout: timeout
                    ) {
                        paneID = Self.descriptorStringValue(pidDesc)
                    }

                    var paneURL = ""
                    if case .descriptor(let pURLDesc) = try? sendGet(
                        target: target,
                        bundleIdentifier: bundleIdentifier,
                        specifier: Self.makeProperty(AECode.qspaceURLString, of: Self.makeProperty(AECode.qspaceRootItem, of: paneSpec)),
                        timeout: timeout
                    ) {
                        paneURL = Self.descriptorStringValue(pURLDesc)
                    }

                    let isActivePane = (!activePaneID.isEmpty && paneID == activePaneID) || (activePaneID.isEmpty && pIdx == 1)
                    if !paneURL.isEmpty {
                        if isActivePane {
                            emittedActive = true
                            records.append(DirectQSpaceFolderRecord(
                                windowIndex: wIdx,
                                isActive: wIdx == 1,
                                role: "active_pane",
                                rawURL: paneURL,
                                itemName: nil,
                                windowTitle: wName
                            ))
                        } else {
                            records.append(DirectQSpaceFolderRecord(
                                windowIndex: wIdx,
                                isActive: false,
                                role: "pane",
                                rawURL: paneURL,
                                itemName: nil,
                                windowTitle: wName
                            ))
                        }
                    }

                    let tabsSpec = Self.makeAllElements(desiredClass: AECode.qspaceTab, container: paneSpec)
                    if case .descriptor(let tDesc) = try? sendGet(
                        target: target,
                        bundleIdentifier: bundleIdentifier,
                        specifier: Self.makeProperty(AECode.qspaceURLString, of: Self.makeProperty(AECode.qspaceRootItem, of: tabsSpec)),
                        timeout: timeout
                    ) {
                        let roleTag = isActivePane ? "active_pane_tab" : "pane_tab"
                        for tabURL in Self.extractStringList(tDesc) where !tabURL.isEmpty {
                            records.append(DirectQSpaceFolderRecord(
                                windowIndex: wIdx,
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

            if !emittedActive {
                if case .descriptor(let wURLDesc) = try? sendGet(
                    target: target,
                    bundleIdentifier: bundleIdentifier,
                    specifier: Self.makeProperty(AECode.qspaceURLString, of: Self.makeProperty(AECode.qspaceRootItem, of: winSpec)),
                    timeout: timeout
                ) {
                    let wURL = Self.descriptorStringValue(wURLDesc)
                    if !wURL.isEmpty {
                        records.append(DirectQSpaceFolderRecord(
                            windowIndex: wIdx,
                            isActive: wIdx == 1,
                            role: "window",
                            rawURL: wURL,
                            itemName: nil,
                            windowTitle: wName
                        ))
                    }
                }
            }
        }

        return records
    }

    // MARK: - Pure Assembly Helper (Unit-Testable)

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

    // MARK: - Low-Level AppleEvent Transport

    private func sendGet(
        target: NSAppleEventDescriptor,
        bundleIdentifier: String,
        specifier: NSAppleEventDescriptor,
        requestedType: DescType? = nil,
        timeout: TimeInterval
    ) throws -> SendOutcome {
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
        return try dispatchAppleEvent(event, bundleIdentifier: bundleIdentifier, timeout: timeout)
    }

    private func sendCount(
        target: NSAppleEventDescriptor,
        bundleIdentifier: String,
        objectClass: OSType,
        container: NSAppleEventDescriptor?,
        timeout: TimeInterval
    ) throws -> Int {
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kAECoreSuite),
            eventID: AEEventID(kAECountElements),
            targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        event.setParam(container ?? NSAppleEventDescriptor.null(), forKeyword: AEKeyword(keyDirectObject))
        event.setParam(NSAppleEventDescriptor(typeCode: objectClass), forKeyword: AEKeyword(keyAEObjectClass))

        let outcome = try dispatchAppleEvent(event, bundleIdentifier: bundleIdentifier, timeout: timeout)
        if case .descriptor(let desc) = outcome, let desc {
            return max(0, Int(desc.int32Value))
        }
        return 0
    }

    private func dispatchAppleEvent(
        _ event: NSAppleEventDescriptor,
        bundleIdentifier: String,
        timeout: TimeInterval
    ) throws -> SendOutcome {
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

    // MARK: - Bounded Off-Pool Execution with Autoreleasepool

    private func runWithTimeout<T: Sendable>(
        bundleIdentifier: String,
        timeout: TimeInterval,
        work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let box = DirectAEOneShotBox<Result<T, Error>>()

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

                ioQueue.async {
                    autoreleasepool {
                        guard !box.isFinished else { return }
                        do {
                            let value = try work()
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
