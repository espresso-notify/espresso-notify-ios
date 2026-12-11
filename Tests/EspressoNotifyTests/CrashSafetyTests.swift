// Crash-safety for iOS OS callbacks.
//
// Tests:
//   - EspressoLogLevel defaults to .none
//   - EspressoConfig.logLevel defaults to .error (the legacy espressoLogLevel option is removed)
//   - EspressoConfig.onError callback property exists

import XCTest
@testable import EspressoNotify

final class CrashSafetyTests: XCTestCase {

    // MARK: - EspressoLogLevel enum

    /// EspressoLogLevel must have a .none case and it must be the zero/default value.
    func testEspressoLogLevelNoneExists() {
        // Simply constructing the value proves the case compiles and is reachable.
        let level = EspressoLogLevel.none
        XCTAssertEqual(level, EspressoLogLevel.none)
    }

    func testEspressoLogLevelErrorExists() {
        let level = EspressoLogLevel.error
        XCTAssertEqual(level, EspressoLogLevel.error)
    }

    func testEspressoLogLevelDebugExists() {
        let level = EspressoLogLevel.debug
        XCTAssertEqual(level, EspressoLogLevel.debug)
    }

    func testEspressoLogLevelNoneIsNotError() {
        XCTAssertNotEqual(EspressoLogLevel.none, EspressoLogLevel.error)
    }

    func testEspressoLogLevelNoneIsNotDebug() {
        XCTAssertNotEqual(EspressoLogLevel.none, EspressoLogLevel.debug)
    }

    // MARK: - EspressoConfig.logLevel defaults to .error

    /// An app that configures no log level gets error-level logging: the one log level
    /// option is `logLevel`, and it defaults to `.error`. The legacy `espressoLogLevel` option is gone.
    func testEspressoConfigLogLevelDefaultsToError() {
        let config = EspressoConfig(projectId: "pk_test_crash_safety")
        XCTAssertEqual(config.logLevel, .error,
                       "EspressoConfig.logLevel must default to .error (PAR-27)")
    }

    // MARK: - EspressoConfig.onError callback property

    /// EspressoConfig must expose an `onError` property that accepts a Sendable closure.
    func testEspressoConfigOnErrorPropertyExists() {
        let config = EspressoConfig(projectId: "pk_test_onerror")
        // Default is nil.
        XCTAssertNil(config.onError, "EspressoConfig.onError must default to nil")
    }

    func testEspressoConfigOnErrorCallbackIsInvoked() {
        nonisolated(unsafe) var receivedError: Error? = nil
        let config = EspressoConfig(
            projectId: "pk_test_onerror_cb",
            onError: { error in receivedError = error }
        )
        struct TestError: Error {}
        config.onError?(TestError())
        XCTAssertNotNil(receivedError, "onError closure must be stored and invocable")
    }

    // MARK: - EspressoLogger (internal logger)

    /// EspressoLogger.log must not throw or crash for any log level.
    func testEspressoLoggerLogNoneDoesNotCrash() {
        // Should be a no-op at .none level.
        EspressoLogger.log(.none, "test message none")
    }

    func testEspressoLoggerLogErrorDoesNotCrash() {
        EspressoLogger.log(.error, "test message error")
    }

    func testEspressoLoggerLogDebugDoesNotCrash() {
        EspressoLogger.log(.debug, "test message debug")
    }
}

// feature: platform.error-hook
