// How the offline queue judges what happened to an event.
//
// The rules are the React Native queue's (`_classifySendError`, `_classifyForPath`,
// `_queueBackoffMs`, `_expire`), written as pure functions so every class has a test:
//
//   delivered   2xx: the event is removed.
//   drop        a 4xx other than 408 and 429: retrying cannot fix it. Removed and reported once.
//   retry       no network, 408, 429, 5xx: kept, with a back-off (5 s doubling to 15 min, jittered to
//               between half and all of it). A `Retry-After` holds the whole queue (stretched by 0 to
//               25%, cut at one hour).
//   race        a lifecycle event answered 404 `token_not_found` / `unknown_device`: the event reached
//               the server before the register of its token (a token rotation). Kept for a few more
//               tries (4 in all, like React Native) before it counts as refused.
//   signing     `signingUnavailable`: the request could not be signed and was not sent. Kept, like a
//               network failure, and retried on the next flush; it expires with the 3-day age limit.
//   sdk         an error of the SDK itself (not a server answer): removed.
//
// An event also expires: after 3 days in the queue, and an `app_opened` after 30 minutes, because a
// late copy would fall in the wrong attribution window of the server (React Native does not queue it
// at all).

import Foundation

enum QueueClassifier {

    // MARK: - Outcome

    enum Outcome: Equatable {
        /// Removed from the queue after a refusal for good (`status`, `code`) or an error of the SDK (`status` 0).
        case drop(status: Int, code: String?)
        /// Kept. `retryAfter` is the server's wait in seconds when it sent one; `race` marks the
        /// register race of a lifecycle event, which says nothing about the network.
        case retry(retryAfter: Int?, network: Bool, race: Bool)
    }

    // MARK: - Limits

    /// An event older than this is not worth sending any more (3 days).
    static let maxAge: TimeInterval = 3 * 24 * 60 * 60
    /// An `app_opened` older than this is dropped (30 minutes): the server correlates it with the
    /// pushes sent to the token in the last 30 minutes, so a late copy would credit the wrong send.
    static let appOpenedMaxAge: TimeInterval = 30 * 60
    /// Tries in all for a lifecycle event the server answers with the token race.
    static let tokenRaceAttempts = 4
    /// The back-off before the second try, in seconds; it doubles with each failure.
    static let backoffBase: TimeInterval = 5
    /// The longest back-off (15 minutes).
    static let backoffCap: TimeInterval = 15 * 60
    /// The longest a `Retry-After` pauses the queue (1 hour).
    static let retryAfterCap: TimeInterval = 60 * 60
    /// The most a `Retry-After` is stretched: 25% on top of what the server asked.
    static let retryAfterJitter = 0.25
    /// A pass stops after this many failures in a row: the network or the server is down.
    static let passFailureLimit = 3

    static let trackEndpoint = "/v1/notifications/track"
    static let lifecycleEndpoint = "/v1/devices/lifecycle"

    // MARK: - Classification

    /// How the queue judges the failure of one send. `attempt` is the number of this try (1 for the
    /// first). Never called for a success.
    static func classify(_ error: Error, endpoint: String, attempt: Int) -> Outcome {
        switch error {
        case EspressoNotifyError.http(let status, let code, let retryAfter, _):
            if status == 408 || status == 429 || status >= 500 {
                return .retry(retryAfter: retryAfter, network: false, race: false)
            }
            if status == 404, endpoint == lifecycleEndpoint, isTokenRace(code), attempt < tokenRaceAttempts {
                return .retry(retryAfter: nil, network: false, race: true)
            }
            return .drop(status: status, code: code)
        case EspressoNotifyError.signatureDeviceMismatch:
            // The server holds the token for another device id: the same event is refused again, so drop it.
            return .drop(status: 403, code: EspressoTransport.signatureDeviceMismatchCode)
        case EspressoNotifyError.unknownSigningKey:
            return .drop(status: 401, code: EspressoTransport.unknownSigningKeyCode)
        case EspressoNotifyError.transport:
            return .retry(retryAfter: nil, network: true, race: false)
        case EspressoNotifyError.signingUnavailable:
            // The request could not be signed, so nothing was sent. The signer may come back (a locked
            // device, a Keychain that is not ready yet): keep the event and try on the next flush.
            return .retry(retryAfter: nil, network: false, race: false)
        case is EspressoNotifyError:
            // consentRequired, notInitialized, invalidProjectId: the SDK refused, not the server.
            return .drop(status: 0, code: nil)
        default:
            // A failure that is not ours (a bare URLError from a transport double): treat it as the network.
            return .retry(retryAfter: nil, network: true, race: false)
        }
    }

    /// The server's way of saying "I do not hold this token (yet)".
    private static func isTokenRace(_ code: String?) -> Bool {
        code == "token_not_found" || code == "unknown_device"
    }

    // MARK: - Waiting

    /// The wait before attempt number `attempts` + 1: 5 s doubling to 15 min, jittered to between
    /// half of it and all of it. `random` is a number in `0..<1`.
    static func backoff(afterAttempts attempts: Int, random: Double) -> TimeInterval {
        let exponent = Double(max(0, attempts - 1))
        let full = min(backoffCap, backoffBase * pow(2, exponent))
        return full * (0.5 + 0.5 * random)
    }

    /// How long a `Retry-After` of `seconds` holds the queue: what the server asked plus a random
    /// 0 to 25%, cut at one hour. `random` is a number in `0..<1`.
    static func retryAfterHold(seconds: Int, random: Double) -> TimeInterval {
        min(retryAfterCap, TimeInterval(max(0, seconds)) * (1 + retryAfterJitter * random))
    }

    // MARK: - Expiry

    /// Whether an event queued at `createdAt` is too old to send at `now`.
    static func isExpired(endpoint: String, body: Data, createdAt: Date, now: Date) -> Bool {
        let age = now.timeIntervalSince(createdAt)
        if age > maxAge { return true }
        return age > appOpenedMaxAge && isAppOpened(endpoint: endpoint, body: body)
    }

    /// Whether the event is the `app_opened` sentinel of the track route.
    static func isAppOpened(endpoint: String, body: Data) -> Bool {
        guard endpoint == trackEndpoint,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { return false }
        return object["event"] as? String == "app_opened"
    }
}

// MARK: - Event ids

enum EventID {
    /// A new id for an event that may be sent again from the queue: the server counts
    /// two sends with the same id once. 36 characters of `[a-f0-9-]`, inside the server's
    /// `^[A-Za-z0-9_-]{8,64}$`.
    static func make() -> String { UUID().uuidString.lowercased() }
}
