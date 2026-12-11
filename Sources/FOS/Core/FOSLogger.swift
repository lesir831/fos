import Foundation
import os

/// Categorized structured logger backed by Apple's Unified Logging (`os.Logger`).
public struct FOSLogger: Sendable {
    public static let subsystem = "net.lesir.fos"

    public static let app = FOSLogger(category: "App")
    public static let dialog = FOSLogger(category: "Dialog")
    public static let navigation = FOSLogger(category: "Navigation")
    public static let providers = FOSLogger(category: "Providers")
    public static let ui = FOSLogger(category: "UI")
    public static let settings = FOSLogger(category: "Settings")
    public static let matcher = FOSLogger(category: "Matcher")

    public let category: String
    private let logger: os.Logger

    public init(category: String) {
        self.category = category
        self.logger = os.Logger(subsystem: Self.subsystem, category: category)
    }

    public func debug(_ message: String) {
        logger.debug("\(message, privacy: .public)")
    }

    public func info(_ message: String) {
        logger.info("\(message, privacy: .public)")
    }

    public func notice(_ message: String) {
        logger.notice("\(message, privacy: .public)")
    }

    public func warning(_ message: String) {
        logger.warning("\(message, privacy: .public)")
    }

    public func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
    }

    public func fault(_ message: String) {
        logger.fault("\(message, privacy: .public)")
    }
}
