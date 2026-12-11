// The `received` report of the Notification Service Extension.
//
// The extension calls `NSEReceivedReporter.report` for every push that carries a notification id.
// The logic lives in the core module, not in the extension target, because only the core module
// is reachable from the unit tests: a test drives the same code the extension runs.
//
// Order of the checks:
//   1. consent: with `requireConsent` on and no consent given the report is dropped before any
//      read or write, so no request leaves the device and no queue entry is written;
//   2. a push token and a device id: without a token there is nothing to attribute the event to;
//   3. durable first: the entry is in the App Group queue file before the request starts and is
//      removed when the server answers 2xx; what stays is sent by the app (`NSEQueue`).

import Foundation

package enum NSEReceivedReporter {

    /// Report `received` for `notificationId`.
    ///
    /// - Parameters:
    ///   - appGroupId: the App Group of the app and the extension.
    ///   - session: the (pinned) session of the extension.
    ///   - pushToken: reads the token the app stored in the shared Keychain group.
    ///   - deviceId: reads the device id from the same place.
    ///   - queueFile: the App Group queue file; `nil` when the container is unavailable.
    ///   - queueCipher: seals the queue file with the app's key; `nil` when the
    ///     extension cannot read the key, in which case the file stays plain until the app seals it.
    ///   - signer: builds the signer for a device id (the app's shared key, never a new key).
    package static func report(
        notificationId: UInt,
        appGroupId: String,
        session: URLSession,
        pushToken: (String) -> String?,
        deviceId: (String) -> String?,
        queueFile: URL?,
        queueCipher: (any QueueCipher)? = nil,
        signer: (String?, String) -> (any RequestSigning)? = { NSEHelpers.makeSigner(deviceId: $0, appGroupId: $1) }
    ) async {
        // No consent, no `received` and no queue entry.
        guard NSEConsent.reportingAllowed(appGroupId: appGroupId) else { return }

        // An app that requires pinning and has no pin sends nothing from here either.
        if let defaults = UserDefaults(suiteName: appGroupId) {
            let pins = defaults.array(forKey: "espresso.pins") as? [String] ?? []
            guard TransportPolicy.pinningAllowsRequest(
                requirePinning: defaults.bool(forKey: "espresso.requirePinning"), pins: pins) else { return }
        }

        guard let token = pushToken(appGroupId), !token.isEmpty else { return }

        // Body: { notification_id: UInt, event: "received", push_token: String }
        guard let body = NSEHelpers.buildReceivedPayload(notificationId: notificationId, pushToken: token)
        else { return }

        // baseURL and projectId: non-secret, written by the app at init.
        guard
            let defaults = UserDefaults(suiteName: appGroupId),
            let baseURLString = defaults.string(forKey: "espresso.baseURL"),
            let baseURL = URL(string: baseURLString),
            let projectId = defaults.string(forKey: "espresso.projectId")
        else { return }

        // The app reports `received` from `willPresent` only when no marker says the extension took it.
        ReceivedMarkers.record(notificationId, appGroupId: appGroupId)

        // Durable first.
        let entry = NSEQueue.Entry(endpoint: NSEHelpers.trackEndpoint, body: body)
        if let queueFile { NSEQueue.append(entry, to: queueFile, cipher: queueCipher) }

        guard let urlRequest = NSEHelpers.buildTrackURLRequest(
            baseURL: baseURL, projectId: projectId, body: body,
            signer: signer(deviceId(appGroupId), appGroupId)
        ) else { return }

        if let (_, response) = try? await session.data(for: urlRequest),
           let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
           let queueFile {
            // Delivered: nothing left for the app to send.
            NSEQueue.remove(ids: [entry.id], from: queueFile, cipher: queueCipher)
        }
    }
}
