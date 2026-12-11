// Delivery reports in batches.
//
// When a campaign reaches a million devices each one reports `received` (and later `dismissed`)
// within seconds, one request each. Two rules flatten that, the same as the React Native SDK:
//
//   SPREAD  `received` and `dismissed` wait a random 0 to 30 s before they go, so the reports of a
//           crowd arrive over half a minute. `opened` and `clicked` are what a person just did and
//           go at once.
//   BATCH   what is due goes in as few requests as possible, at most 20 events each, to
//           `POST /v1/notifications/track/batch` (one device lookup for up to 20 events).
//
// A lone event goes to the single route with the body the SDK always sent. If the server has no
// batch route (404 without a code; a 404 `unknown_device` is the answer of a route that exists)
// the queue uses single requests for the rest of the process and loses no event.
//
// The queue (`EspressoStore`) owns the persistence, the back-off and the classification; this file
// holds the pure parts: which queued events can travel in a batch, the batch body, and how to read
// the per-event answer.

import Foundation

enum TrackBatch {

    static let path = "/v1/notifications/track/batch"

    /// The most events one request carries (the server refuses more with 400 `batch_too_large`).
    static let maxEvents = 20

    /// `received` and `dismissed` wait a random time from 0 up to this many seconds.
    static let spreadWindow: TimeInterval = 30

    /// The delivery events that may travel in a batch. `converted`, `app_opened` and custom events
    /// always go alone.
    static let batchableEvents: Set<String> = ["opened", "clicked", "received", "dismissed"]

    /// The events that wait their spread before they go.
    static let spreadEvents: Set<String> = ["received", "dismissed"]

    // MARK: - A queued event as a batch member

    struct Member: Equatable {
        let notificationId: Int
        let event: String
        let pushToken: String
        /// The `event_id` the event carries, when it has one.
        let eventId: String?
        /// The `action_id` of a `clicked` event, when it has one.
        var actionId: String? = nil
    }

    /// The batch member a queued `track` body is, or `nil` when the event must go alone: another
    /// route, another event, no notification id, no token, or a field the batch cannot carry.
    static func member(endpoint: String, body: Data) -> Member? {
        guard endpoint == QueueClassifier.trackEndpoint,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let event = object["event"] as? String, batchableEvents.contains(event),
              let id = object["notification_id"] as? Int, id > 0,
              let token = object["push_token"] as? String, !token.isEmpty
        else { return nil }
        let carried: Set<String> = ["event", "notification_id", "push_token", "event_id", "action_id"]
        guard Set(object.keys).isSubset(of: carried) else { return nil }
        // Only a `clicked` event carries an action id; on any other the body goes alone.
        if object["action_id"] != nil && event != "clicked" { return nil }
        return Member(notificationId: id, event: event, pushToken: token, eventId: object["event_id"] as? String,
                      actionId: object["action_id"] as? String)
    }

    /// Whether a body is an event that waits its spread (`received`, `dismissed`).
    static func isSpreadEvent(endpoint: String, body: Data) -> Bool {
        guard let member = member(endpoint: endpoint, body: body) else { return false }
        return spreadEvents.contains(member.event)
    }

    // MARK: - The request

    /// `{"events": [{event, notification_id[, event_id][, action_id]}], "push_token": ...}`, keys sorted.
    static func body(for members: [Member]) -> Data? {
        guard let token = members.first?.pushToken else { return nil }
        let events: [[String: Any]] = members.map { member in
            var item: [String: Any] = ["event": member.event, "notification_id": member.notificationId]
            if let eventId = member.eventId { item["event_id"] = eventId }
            if member.event == "clicked", let actionId = member.actionId { item["action_id"] = actionId }
            return item
        }
        return try? JSONSerialization.data(withJSONObject: ["push_token": token, "events": events], options: .sortedKeys)
    }

    // MARK: - The answer

    /// What the server said about one event of an accepted batch.
    enum Verdict: Equatable {
        case recorded
        /// Rejected for a reason that can pass (`rate_limited`, `track_unavailable`): keep the event.
        case retry(retryAfter: Int?)
        /// Rejected for good: drop the event.
        case refused(code: String?)
    }

    /// The answer of `POST /v1/notifications/track/batch`: `{recorded, rejected, results: [...]}`.
    struct Response: Decodable {
        struct Result: Decodable {
            let index: Int
            let status: String
            let code: String?
            let retryAfter: Int?
            enum CodingKeys: String, CodingKey { case index, status, code, retryAfter = "retry_after" }
        }
        let results: [Result]?
    }

    /// The verdict for each of `count` events. An event with no entry in the answer, or a `recorded`
    /// one, counts as recorded.
    static func verdicts(count: Int, response: Response?) -> [Verdict] {
        var verdicts = [Verdict](repeating: .recorded, count: count)
        for result in response?.results ?? [] where result.status == "rejected" && verdicts.indices.contains(result.index) {
            if result.code == "rate_limited" || result.code == "track_unavailable" {
                verdicts[result.index] = .retry(retryAfter: result.retryAfter)
            } else {
                verdicts[result.index] = .refused(code: result.code)
            }
        }
        return verdicts
    }
}
