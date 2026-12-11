// Retry for the calls that must not be lost: `register` and `identify`.
//
// Same rules as the React Native SDK, 6 tries in all (the first call and five retries):
//
//   - a failure that can pass is tried again: no network (a transport error), 408, 429 and 5xx;
//     any other 4xx, a failed pin check, a cancelled call and an error of the SDK itself are final;
//   - the wait is a back-off with FULL jitter (a random number from 0 up to 1 s, doubling with each
//     failure, capped at 5 minutes), so thousands of devices that failed together do not come back
//     together;
//   - a `Retry-After` of the server wins over the back-off; it is obeyed and then stretched by a
//     random 0 to 25% (cut at one hour), so the devices told "wait 30 s" do not all return in the
//     same second.

import Foundation

struct RetryPolicy: Sendable {
    /// Tries in all, the first one included.
    let maxAttempts: Int
    /// The back-off window before the second try, in seconds; it doubles with each failure.
    let baseDelay: TimeInterval
    /// The longest back-off window, in seconds.
    let maxDelay: TimeInterval
    /// The longest a `Retry-After` is obeyed, in seconds.
    let retryAfterCap: TimeInterval
    /// The most a `Retry-After` is stretched: 25% on top of what the server asked.
    let retryAfterJitter: Double
    /// Waits `seconds`. A test replaces it to record the waits without sleeping.
    let sleep: @Sendable (TimeInterval) async throws -> Void
    /// A number in `0..<1`. A test replaces it to fix the jitter.
    let random: @Sendable () -> Double

    init(
        maxAttempts: Int,
        baseDelay: TimeInterval = 1,
        maxDelay: TimeInterval = 300,
        retryAfterCap: TimeInterval = 3600,
        retryAfterJitter: Double = 0.25,
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { seconds in
            try await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        },
        random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }
    ) {
        self.maxAttempts = max(1, maxAttempts)
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
        self.retryAfterCap = retryAfterCap
        self.retryAfterJitter = retryAfterJitter
        self.sleep = sleep
        self.random = random
    }

    /// What the running SDK uses: 6 tries in all, the first call and five retries, like the other SDKs.
    static let standard = RetryPolicy(maxAttempts: 6)

    /// One try, no retry. What a unit test of `EspressoNotifyDevices` gets unless it asks for more.
    static let none = RetryPolicy(maxAttempts: 1)

    /// The wait before the try that follows failed attempt number `attempt` (1 for the first
    /// failure): `Retry-After` stretched when the server sent one, else the full-jitter back-off.
    func wait(afterAttempt attempt: Int, retryAfter: Int?) -> TimeInterval {
        if let retryAfter, retryAfter >= 0 {
            let asked = TimeInterval(retryAfter)
            return min(retryAfterCap, asked * (1 + retryAfterJitter * random()))
        }
        let exponent = Double(max(0, attempt - 1))
        let window = min(maxDelay, baseDelay * pow(2, exponent))
        return random() * window
    }

    /// Whether trying again can help (see the header).
    static func isRetryable(_ error: Error) -> Bool {
        switch error {
        case EspressoNotifyError.http(let status, _, _, _):
            return status == 408 || status == 429 || status >= 500
        case EspressoNotifyError.transport(let underlying):
            return isRetryableTransportFailure(underlying)
        case EspressoNotifyError.signatureDeviceMismatch, EspressoNotifyError.unknownSigningKey:
            // The same signed request gets the same refusal: never retried.
            return false
        case is CancellationError:
            return false
        default:
            return false
        }
    }

    /// A transport failure is retried unless it is a refusal that repeating cannot change: a call
    /// the app cancelled, a failed TLS or pin check, or a cleartext connection the platform blocks.
    private static func isRetryableTransportFailure(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return true }
        switch urlError.code {
        case .cancelled,
             .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid,
             .clientCertificateRejected, .clientCertificateRequired,
             .appTransportSecurityRequiresSecureConnection, .badURL, .unsupportedURL:
            return false
        default:
            return true
        }
    }

    /// Run `operation`; when it fails with a retryable error wait and run it again, up to
    /// `maxAttempts` tries. Throws the last error.
    func run<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        var attempt = 1
        while true {
            do {
                return try await operation()
            } catch {
                guard attempt < maxAttempts, Self.isRetryable(error), !Task.isCancelled else { throw error }
                var retryAfter: Int?
                if case EspressoNotifyError.http(_, _, let seconds, _) = error { retryAfter = seconds }
                let seconds = wait(afterAttempt: attempt, retryAfter: retryAfter)
                EspressoLog.verbose("retrying in \(Int(seconds)) s (try \(attempt + 1) of \(maxAttempts))")
                try await sleep(seconds)
                attempt += 1
            }
        }
    }
}
