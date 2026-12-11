// SDK logging over os.Logger, honoring `EspressoConfig.logLevel`.
//
// One channel: every SDK diagnostic goes through `EspressoLog`, which gates on the level the
// host configured and writes with `os.Logger` (subsystem "com.espressonotify.sdk"). Nothing
// uses print.
//
// What a message may contain: the operation, an HTTP status, an endpoint path and an
// error type. NEVER a push token, an external id, a project key or a notification payload.
// Call sites pass fixed text and values that are safe by construction; the log test drives the
// real flows with secret values and fails when one reaches the output.

import Foundation
import os

enum EspressoLog {

    /// Subsystem shared by every message, so the host can filter with
    /// `log stream --predicate 'subsystem == "com.espressonotify.sdk"'`.
    static let subsystem = "com.espressonotify.sdk"

    /// The level currently honored. Set from the configuration by `EspressoNotify.initialize`.
    /// Default `.error`, the same as `EspressoConfig.logLevel`.
    nonisolated(unsafe) static var level: EspressoNotifyLogLevel = .error

    /// Test seam: receives each emitted line (after level filtering) in addition to os.Logger.
    nonisolated(unsafe) static var sink: (@Sendable (EspressoNotifyLogLevel, String) -> Void)?

    private static let logger = Logger(subsystem: subsystem, category: "sdk")

    /// A log-safe description of an error: the SDK's own errors by their message (which never
    /// carries a response body), anything else by its type name only.
    static func describe(_ error: Error) -> String {
        if let sdkError = error as? EspressoNotifyError { return sdkError.errorDescription ?? "EspressoNotifyError" }
        return String(describing: type(of: error))
    }

    static func isEnabled(_ messageLevel: EspressoNotifyLogLevel) -> Bool {
        messageLevel != .none && messageLevel.rawValue <= level.rawValue
    }

    static func error(_ message: @autoclosure () -> String)   { emit(.error, message) }
    static func warn(_ message: @autoclosure () -> String)    { emit(.warn, message) }
    static func info(_ message: @autoclosure () -> String)    { emit(.info, message) }
    static func verbose(_ message: @autoclosure () -> String) { emit(.verbose, message) }

    private static func emit(_ messageLevel: EspressoNotifyLogLevel, _ message: () -> String) {
        guard isEnabled(messageLevel) else { return }
        write(messageLevel, message())
    }

    /// Write a line that the caller already decided to log (no level check here).
    static func write(_ messageLevel: EspressoNotifyLogLevel, _ text: String) {
        sink?(messageLevel, text)
        switch messageLevel {
        case .none:    break
        case .error:   logger.error("\(text, privacy: .public)")
        case .warn:    logger.warning("\(text, privacy: .public)")
        case .info:    logger.info("\(text, privacy: .public)")
        case .verbose: logger.debug("\(text, privacy: .public)")
        }
    }
}
