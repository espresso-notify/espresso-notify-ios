// Notification preferences: which categories a user opted out of.
//
//   POST /v1/preferences/query   {external_id, push_token}                       -> [{category_identifier, opted_out}]
//   POST /v1/preferences         {external_id, push_token, preferences: [...]}   -> {updated}
//
// The server answers only for a device that is linked to that user, so the device must have been
// identified (or registered with a user) first. The two values travel in the body, never in a URL.
// The limits are the React Native SDK's: 1 to 50 preferences per call, each identifier 1 to 64
// UTF-8 bytes (and not blank). Unlike an event, a preferences call throws on every failure.

import Foundation

extension EspressoNotify {

    /// A user's choice for one notification category.
    public struct Preference: Sendable, Equatable {
        /// The category identifier, 1 to 64 bytes.
        public let categoryIdentifier: String
        /// `true` stops the sends of the category to the user; `false` puts the user back in it.
        public let optedOut: Bool

        /// - Parameters:
        ///   - categoryIdentifier: The category, 1 to 64 UTF-8 bytes, not blank.
        ///   - optedOut: `true` to stop the sends of the category to the user.
        public init(categoryIdentifier: String, optedOut: Bool) {
            self.categoryIdentifier = categoryIdentifier
            self.optedOut = optedOut
        }
    }

    /// Read the preferences of a user: one entry for each category the user opted out of (or back
    /// into).
    ///
    /// - Parameters:
    ///   - externalId: The user. Without it the call uses the user the SDK identified
    ///     (`identify`, or `register` with a user).
    ///   - identityToken: The signed token that proves the user, for projects that verify
    ///     identity. Without it the SDK sends the token it kept for the user; when the server says
    ///     it expired, the SDK asks `EspressoConfig.identityTokenProvider` for a new one, once.
    /// - Throws: `EspressoNotifyError.notInitialized`, `.sdkDisabled`, `.consentRequired`,
    ///   `.invalidArgument` (no user or no push token yet) and the typed `.http` / `.transport`
    ///   error of a failed call.
    public static func getPreferences(externalId: String? = nil, identityToken: String? = nil) async throws -> [Preference] {
        let target = try await preferencesTarget(externalId: externalId)
        let transport = target.transport
        let fields: [String: String] = ["external_id": target.externalId, "push_token": target.token]
        let answer: [PreferenceWire] = try await target.identityTokens.run(
            externalId: target.externalId, token: identityToken
        ) { token in
            var sent: [String: String] = fields
            if let token { sent["identity_token"] = token }
            let body = try JSONSerialization.data(withJSONObject: sent, options: .sortedKeys)
            return try await transport.sendDecodable(
                EspressoRequest(method: "POST", path: "/v1/preferences/query", body: body), op: "getPreferences")
        }
        return answer.map { Preference(categoryIdentifier: $0.categoryIdentifier ?? "", optedOut: $0.optedOut == true) }
    }

    /// Write preferences: a category with `optedOut: true` stops receiving sends of that category.
    ///
    /// - Parameters:
    ///   - preferences: 1 to 50 preferences, each identifier 1 to 64 bytes and not blank.
    ///   - externalId: The user; see `getPreferences(externalId:identityToken:)`.
    ///   - identityToken: The signed token that proves the user; see `getPreferences(externalId:identityToken:)`.
    /// - Returns: The number of preferences the server wrote.
    /// - Throws: the errors of `getPreferences(externalId:identityToken:)`, and `.invalidArgument` before any call
    ///   for a list or an identifier outside the limits.
    @discardableResult
    public static func setPreferences(
        _ preferences: [Preference], externalId: String? = nil, identityToken: String? = nil
    ) async throws -> Int {
        guard !preferences.isEmpty, preferences.count <= PreferenceRules.maxItems else {
            throw EspressoNotifyError.invalidArgument("preferences must have 1 to \(PreferenceRules.maxItems) items")
        }
        for preference in preferences where !PreferenceRules.isValidIdentifier(preference.categoryIdentifier) {
            throw EspressoNotifyError.invalidArgument(
                "each preference needs a categoryIdentifier of 1 to \(PreferenceRules.maxIdentifierBytes) bytes")
        }
        let target = try await preferencesTarget(externalId: externalId)
        let items: [[String: Any]] = preferences.map {
            ["category_identifier": $0.categoryIdentifier, "opted_out": $0.optedOut]
        }
        nonisolated(unsafe) let fields: [String: Any] = [
            "external_id": target.externalId, "push_token": target.token, "preferences": items,
        ]
        let transport = target.transport
        let answer: PreferencesUpdated = try await target.identityTokens.run(
            externalId: target.externalId, token: identityToken
        ) { token in
            var sent = fields
            if let token { sent["identity_token"] = token }
            let body = try JSONSerialization.data(withJSONObject: sent, options: .sortedKeys)
            return try await transport.sendDecodable(
                EspressoRequest(method: "POST", path: "/v1/preferences", body: body), op: "setPreferences")
        }
        return answer.updated ?? preferences.count
    }

    // MARK: - private

    private struct Target {
        let externalId: String
        let token: String
        let transport: any EspressoTransportingWithBody
        let identityTokens: IdentityTokenRenewal
    }

    /// The user and the token a preferences call is for; throws when the SDK may not call, or when
    /// either value is missing.
    private static func preferencesTarget(externalId: String?) async throws -> Target {
        let runtime = try requireRuntime()
        if await runtime.store.sdkDisabled { throw EspressoNotifyError.sdkDisabled }
        if await runtime.store.needsConsentGate { throw EspressoNotifyError.consentRequired }
        guard let transport = runtime.transport as? EspressoTransportingWithBody else {
            throw EspressoNotifyError.invalidArgument("the transport cannot read an answer")
        }
        let storedUser = await runtime.store.externalId
        guard let user = DevicesInternal.nonEmpty(externalId) ?? DevicesInternal.nonEmpty(storedUser) else {
            throw EspressoNotifyError.invalidArgument(
                "externalId is required, or identify the device first so the SDK knows the user")
        }
        let storedToken = await runtime.store.lastToken
        guard let token = DevicesInternal.nonEmpty(storedToken) else {
            throw EspressoNotifyError.invalidArgument("the device has no push token yet")
        }
        return Target(externalId: user, token: token, transport: transport, identityTokens: runtime.identityTokens)
    }
}

private enum DevicesInternal {
    static func nonEmpty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}

/// The limits of the preferences calls (React Native: `MAX_PREFERENCE_ITEMS`,
/// `MAX_CATEGORY_IDENTIFIER_BYTES`).
enum PreferenceRules {
    static let maxItems = 50
    static let maxIdentifierBytes = 64

    static func isValidIdentifier(_ identifier: String) -> Bool {
        !identifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && identifier.utf8.count <= maxIdentifierBytes
    }
}

private struct PreferenceWire: Decodable {
    let categoryIdentifier: String?
    let optedOut: Bool?
    enum CodingKeys: String, CodingKey { case categoryIdentifier = "category_identifier", optedOut = "opted_out" }
}

private struct PreferencesUpdated: Decodable {
    let updated: Int?
}
