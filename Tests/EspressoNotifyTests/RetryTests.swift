// Register and identify retry a failure that can pass, with exponential
// back-off and jitter, honoring Retry-After, up to 6 tries.
//
// feature: queue.retry
//
//   - the retryable statuses (408, 429, 5xx) and transport failures are tried again
//   - every other 4xx, a failed pin check, a cancelled call and an SDK error are final
//   - 6 tries in all, then the last error
//   - the back-off: a random wait up to a window that starts at 1 s, doubles and stops at 5 min
//   - Retry-After wins, is stretched by 0 to 25% and is cut at one hour
//   - register and identify retry through the facade; the default of a unit test is one try
//
// The 429 answer is the generated fixture error_429_retry_after.json (status and Retry-After).

import XCTest
@testable import EspressoNotify

private actor WaitLog {
    private(set) var waits: [TimeInterval] = []
    func add(_ seconds: TimeInterval) { waits.append(seconds) }
}

final class RetryTests: XCTestCase {

    private func policy(_ log: WaitLog, maxAttempts: Int = 6, random: Double = 0.5) -> RetryPolicy {
        RetryPolicy(maxAttempts: maxAttempts, sleep: { await log.add($0) }, random: { random })
    }

    private struct Boom: Error {}

    /// Runs `failures` then succeeds with 42; returns the result or the error, and the tries made.
    private func attempt(_ policy: RetryPolicy, failing failures: [Error]) async -> (Result<Int, Error>, Int) {
        let counter = Counter()
        do {
            let value = try await policy.run { () async throws -> Int in
                let n = await counter.next()
                if n <= failures.count { throw failures[n - 1] }
                return 42
            }
            return (.success(value), await counter.value)
        } catch {
            return (.failure(error), await counter.value)
        }
    }

    private actor Counter {
        private(set) var value = 0
        func next() -> Int { value += 1; return value }
    }

    private func http(_ status: Int, retryAfter: Int? = nil) -> Error {
        EspressoNotifyError.http(status: status, code: nil, retryAfter: retryAfter, path: "/v1/devices/register")
    }


    func testRT1_aFailureThatCanPassIsTriedAgain() async throws {
        let cases: [Error] = [http(408), http(429), http(500), http(502), http(503), http(504), http(599),
                              EspressoNotifyError.transport(URLError(.notConnectedToInternet)),
                              EspressoNotifyError.transport(URLError(.timedOut)),
                              EspressoNotifyError.transport(Boom())]
        for failure in cases {
            let log = WaitLog()
            let (result, tries) = await attempt(policy(log), failing: [failure])
            XCTAssertEqual(try result.get(), 42, "\(failure)")
            XCTAssertEqual(tries, 2, "\(failure)")
            let waits = await log.waits
            XCTAssertEqual(waits.count, 1)
        }
    }

    func testRT2_aFinalFailureIsRaisedAtOnce() async throws {
        let cases: [Error] = [http(400), http(401), http(403), http(404), http(409), http(422), http(499),
                              EspressoNotifyError.transport(URLError(.cancelled)),
                              EspressoNotifyError.transport(URLError(.serverCertificateUntrusted)),
                              EspressoNotifyError.transport(URLError(.secureConnectionFailed)),
                              EspressoNotifyError.consentRequired, EspressoNotifyError.notInitialized,
                              EspressoNotifyError.invalidProjectId("x"), CancellationError()]
        for failure in cases {
            let log = WaitLog()
            let (result, tries) = await attempt(policy(log), failing: [failure])
            XCTAssertThrowsError(try result.get(), "\(failure)")
            XCTAssertEqual(tries, 1, "\(failure) is not tried again")
            let waits = await log.waits
            XCTAssertTrue(waits.isEmpty)
        }
    }

    func testRT2b_aCancelledTaskStopsTrying() async throws {
        let log = WaitLog()
        let counter = Counter()
        let retry = policy(log)
        let task = Task {
            try await retry.run { () async throws -> Int in
                _ = await counter.next()
                withUnsafeCurrentTask { $0?.cancel() }
                throw EspressoNotifyError.http(status: 503, code: nil, retryAfter: nil, path: "/x")
            }
        }
        _ = await task.result
        let tries = await counter.value
        XCTAssertEqual(tries, 1)
    }


    func testRT3_sixTriesInAllThenTheLastError() async throws {
        let log = WaitLog()
        let failures: [Error] = (0..<9).map { http(500 + $0) }
        let (result, tries) = await attempt(policy(log), failing: failures)
        XCTAssertEqual(tries, 6)
        guard case .failure(EspressoNotifyError.http(let status, _, _, _)) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(status, 505, "the error of the sixth try")
        let waits = await log.waits
        XCTAssertEqual(waits.count, 5)
    }

    func testRT3b_theStandardPolicyTriesSixTimes() throws {
        // The number of tries is read from the shared constants (retry.attempts is 6), not a literal.
        XCTAssertEqual(RetryPolicy.standard.maxAttempts, try ParityConstants.int("retry.attempts"))
        XCTAssertEqual(RetryPolicy.none.maxAttempts, 1)
    }


    func testRT4_theBackoffIsAJitteredWindowThatDoublesAndIsCapped() async throws {
        let log = WaitLog()
        let failures: [Error] = (0..<20).map { _ in http(503) }
        // random 0.5 → half of each window: 1, 2, 4, 8, 16 s → 0.5, 1, 2, 4, 8.
        _ = await attempt(policy(log, random: 0.5), failing: failures)
        let waits = await log.waits
        XCTAssertEqual(waits, [0.5, 1, 2, 4, 8])

        // The window stops at 5 minutes: from the 10th failure on, half of 300 s.
        let capped = WaitLog()
        _ = await attempt(policy(capped, maxAttempts: 12, random: 0.5), failing: failures)
        let cappedWaits = await capped.waits
        XCTAssertEqual(cappedWaits.last, 150)
        XCTAssertEqual(cappedWaits[8], 128, "window 256 s at the 9th failure")
        // Full jitter: the wait can be 0 and never reaches the window.
        let low = WaitLog()
        _ = await attempt(policy(low, random: 0), failing: failures)
        let lowWaits = await low.waits
        XCTAssertEqual(lowWaits, [0, 0, 0, 0, 0])
    }


    func testRT5_retryAfterWinsAndIsStretchedByUpToAQuarter() async throws {
        // The generated fixture: a 429 with Retry-After 30.
        let answer = try ContractFixtures.errorAnswer("error_429_retry_after.json")
        let asked = try XCTUnwrap(Int(answer.headers["Retry-After"] ?? ""))
        XCTAssertEqual(answer.status, 429)
        let failure = http(answer.status, retryAfter: asked)

        for (random, expected) in [(0.0, 30.0), (0.5, 33.75), (0.999, 30 * (1 + 0.25 * 0.999))] {
            let log = WaitLog()
            let (result, _) = await attempt(policy(log, random: random), failing: [failure])
            XCTAssertEqual(try result.get(), 42)
            let waits = await log.waits
            XCTAssertEqual(try XCTUnwrap(waits.first), expected, accuracy: 0.0001, "random \(random)")
        }
    }

    func testRT5b_retryAfterIsCutAtOneHourAndZeroMeansNoWait() async throws {
        let long = WaitLog()
        _ = await attempt(policy(long, random: 0), failing: [http(503, retryAfter: 7200)])
        let longWaits = await long.waits
        XCTAssertEqual(longWaits, [3600])

        let none = WaitLog()
        _ = await attempt(policy(none, random: 0.9), failing: [http(503, retryAfter: 0)])
        let noneWaits = await none.waits
        XCTAssertEqual(noneWaits, [0])
    }


    private let info = DeviceInfo(deviceId: "device-1", appVersion: "1.0.0", osVersion: "17.0",
                                  timezone: "America/Sao_Paulo", locale: "pt-BR")

    private func devices(_ transport: ScriptedTransport, retry: RetryPolicy?) throws -> EspressoNotifyDevices {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("espresso_retry_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let store = EspressoStore(transport: transport, container: dir)
        if let retry {
            return EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info, retry: retry)
        }
        return EspressoNotifyDevices(transport: transport, store: store, deviceInfo: info)
    }

    func testRT6_registerRetriesThroughTheFacadeUntilTheServerAnswers() async throws {
        let transport = ScriptedTransport()
        transport.script("/v1/devices/register", [httpFailure(503), httpFailure(429, retryAfter: 30), .success(200)])
        let log = WaitLog()
        let devices = try devices(transport, retry: policy(log, random: 0))

        try await devices.register(token: "tok")

        XCTAssertEqual(transport.calls(to: "/v1/devices/register").count, 3)
        let waits = await log.waits
        XCTAssertEqual(waits, [0, 30], "back-off for the 503, Retry-After for the 429")
    }

    func testRT6b_identifyRetriesToo() async throws {
        let transport = ScriptedTransport()
        transport.script("/v1/devices/identify", [httpFailure(500, path: "/v1/devices/identify"),
                                                   .failure(EspressoNotifyError.transport(URLError(.networkConnectionLost))),
                                                   .success(200)])
        let log = WaitLog()
        let devices = try devices(transport, retry: policy(log))

        try await devices.identify(externalId: "user-1001")

        XCTAssertEqual(transport.calls(to: "/v1/devices/identify").count, 3)
    }

    func testRT6c_aRefusalIsNotRetriedAndAUnitTestDefaultsToOneTry() async throws {
        let refusal = try ContractFixtures.errorAnswer("error_403_identity.json")
        let transport = ScriptedTransport()
        transport.script("/v1/devices/register", [httpFailure(refusal.status, code: refusal.bodyObject["code"] as? String)])
        let log = WaitLog()
        let retrying = try devices(transport, retry: policy(log))
        do { try await retrying.register(token: "tok"); XCTFail("must throw") } catch EspressoNotifyError.http(let status, _, _, _) {
            XCTAssertEqual(status, 403)
        }
        XCTAssertEqual(transport.calls(to: "/v1/devices/register").count, 1)

        let single = ScriptedTransport()
        single.script("/v1/devices/register", [httpFailure(503), .success(200)])
        let plain = try devices(single, retry: nil)
        do { try await plain.register(token: "tok"); XCTFail("must throw") } catch EspressoNotifyError.http(let status, _, _, _) {
            XCTAssertEqual(status, 503)
        }
        XCTAssertEqual(single.calls(to: "/v1/devices/register").count, 1, "no retry unless asked")
    }

    func testRT6d_theRunningSdkRetries() throws {
        EspressoNotify.runtime = nil
        defer { EspressoNotify.runtime = nil }
        try EspressoNotify.initialize(EspressoConfig(projectId: "pk_test_abc123"), keychainBackend: InMemoryKeychainBackend())
        let devices = try XCTUnwrap(EspressoNotify.runtime?.devices)
        XCTAssertEqual(devices.retry.maxAttempts, 6)
    }
}
