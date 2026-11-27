import Foundation
import os

nonisolated enum AppLogCategory: String, Sendable {
    case camera = "Camera"
    case vision = "Vision"
    case export = "Export"
    case store = "StoreKit"
    case lifecycle = "Lifecycle"
}

nonisolated enum AppLogger {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "com.qwe8881.ShotTracerMVP"

    private static let cameraLogger = Logger(subsystem: subsystem, category: AppLogCategory.camera.rawValue)
    private static let visionLogger = Logger(subsystem: subsystem, category: AppLogCategory.vision.rawValue)
    private static let exportLogger = Logger(subsystem: subsystem, category: AppLogCategory.export.rawValue)
    private static let storeLogger = Logger(subsystem: subsystem, category: AppLogCategory.store.rawValue)
    private static let lifecycleLogger = Logger(subsystem: subsystem, category: AppLogCategory.lifecycle.rawValue)

    private static func logger(for category: AppLogCategory) -> Logger {
        switch category {
        case .camera: return cameraLogger
        case .vision: return visionLogger
        case .export: return exportLogger
        case .store: return storeLogger
        case .lifecycle: return lifecycleLogger
        }
    }

    static func debug(
        _ message: @autoclosure () -> String,
        category: AppLogCategory = .vision
    ) {
        #if DEBUG
        let text = message()
        logger(for: category).debug("\(text, privacy: .public)")
        #endif
    }

    static func info(
        _ message: @autoclosure () -> String,
        category: AppLogCategory = .lifecycle
    ) {
        #if DEBUG
        let text = message()
        logger(for: category).info("\(text, privacy: .public)")
        #endif
    }

    static func error(
        _ message: @autoclosure () -> String,
        category: AppLogCategory = .camera
    ) {
        #if DEBUG
        let text = message()
        logger(for: category).error("\(text, privacy: .public)")
        #endif
    }
}
