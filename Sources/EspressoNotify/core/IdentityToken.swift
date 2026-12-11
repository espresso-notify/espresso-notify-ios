// The identity token and its single renewal.
//
// A project that verifies identity wants a signed token (a JWT the app's server mints, `sub` = the
// external id) with every call that links a device to a user or reads that user's data. A token
// expires, so the app gives the SDK a provider, `EspressoConfig.identityTokenProvider`, and this
// type runs a call like this:
//
//   1. send the call with the token the app passed, else the one kept for the user;
//   2. answered 401 `identity_token_expired` and a provider is configured: ask the provider for a
//      new token ONCE (calls of one user that expire together share that one provider call), keep
//      it, and send the call again ONCE with it;
//   3. no provider, a provider that throws or returns nothing, a second failure, or any other
//      error (another 401, 403, 400, 503): the error of the call goes to the app. The provider is
//      never asked for them, and never loops.
//
// A call that finds another call of the same user already renewed the token (its own token is
// older than the kept one) sends the kept token and does not call the provider again.
//
// Where a token lives: in memory per user, and in the Keychain for the identified user only (what a
// token rotation after a relaunch sends; `onRenewed` writes it). It is never written to the
// offline queue and never logged. A logout clears every token; a renewal that ends after
// the logout is dropped (the epoch).

import Foundation

actor IdentityTokenRenewal {

    /// What the app gives the SDK: the token for the external id it is handed. It may throw.
    typealias Provider = @Sendable (String) async throws -> String

    private let provider: Provider?
    /// The token the Keychain keeps for the identified user (a relaunch), or `nil`.
    private let stored: @Sendable (String) async -> String?
    /// Called with a token the provider just returned, so the Keychain copy follows.
    private let onRenewed: @Sendable (String, String) async -> Void

    /// The token of each user the app handed over or the provider renewed.
    private var tokens: [String: String] = [:]
    /// The provider calls under way, by external id.
    private var renewals: [String: Task<String?, Never>] = [:]
    /// Changes at every logout, so a renewal that ends after it does not bring a token back.
    private var epoch = 0

    init(
        provider: Provider?,
        stored: @escaping @Sendable (String) async -> String? = { _ in nil },
        onRenewed: @escaping @Sendable (String, String) async -> Void = { _, _ in }
    ) {
        self.provider = provider
        self.stored = stored
        self.onRenewed = onRenewed
    }

    /// Run `send` with the token for `externalId`: `token` when the app passed one, else the one
    /// kept for the user. The call is repeated once with a renewed token on `identity_token_expired`.
    func run<T: Sendable>(
        externalId: String?,
        token: String?,
        _ send: @Sendable (String?) async throws -> T
    ) async throws -> T {
        guard let externalId, !externalId.isEmpty else { return try await send(Self.usable(token)) }

        var sent = Self.usable(token)
        if let sent {
            tokens[externalId] = sent
        } else if let kept = tokens[externalId] {
            sent = kept
        } else if let fromKeychain = Self.usable(await stored(externalId)) {
            sent = fromKeychain
            tokens[externalId] = fromKeychain
        }

        do {
            return try await send(sent)
        } catch let original as EspressoNotifyError where Self.isExpired(original) {
            guard provider != nil else { throw original }
            // Another call of this user may have renewed the token while this one was on its way.
            let fresh: String?
            if let kept = tokens[externalId], kept != sent {
                fresh = kept
            } else {
                fresh = await renew(externalId)
            }
            guard let fresh else { throw original }
            return try await send(fresh)
        }
    }

    /// The renewal the running SDK uses: the provider the app configured, the token the store keeps
    /// for the identified user as the last resort, and a renewed token written back to the store and
    /// the Keychain.
    static func make(provider: Provider?, store: EspressoStore, keychainStore: KeychainStore?) -> IdentityTokenRenewal {
        IdentityTokenRenewal(
            provider: provider,
            stored: { await store.identityToken(for: $0) },
            onRenewed: { await store.keepRenewedIdentityToken($1, for: $0, keychainStore: keychainStore) })
    }

    /// The token kept for `externalId` (the one that worked on the last call), or `nil`.
    func token(for externalId: String) -> String? { tokens[externalId] }

    /// The logout (and a successful erase): no token of any user stays in the SDK.
    func clear() {
        epoch += 1
        tokens.removeAll()
        renewals.removeAll()
    }

    // MARK: - private

    /// One provider call per user at a time; `nil` when it throws, returns no text, or a logout
    /// came meanwhile.
    private func renew(_ externalId: String) async -> String? {
        if let running = renewals[externalId] { return await running.value }
        guard let provider else { return nil }
        let started = epoch
        let renewal = Task<String?, Never> { [weak self] in
            let token = try? await provider(externalId)
            return await self?.finishRenewal(externalId, token: token, started: started)
        }
        renewals[externalId] = renewal
        return await renewal.value
    }

    private func finishRenewal(_ externalId: String, token: String?, started: Int) async -> String? {
        renewals[externalId] = nil
        guard started == epoch, let token = Self.usable(token) else { return nil }
        tokens[externalId] = token
        await onRenewed(externalId, token)
        // A logout during the write above drops what was just kept.
        guard started == epoch else {
            tokens.removeAll()
            return nil
        }
        return token
    }

    /// A token the SDK sends: non-empty, else none (an empty string is no token).
    private static func usable(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }

    /// A 401 whose code says only the time failed (any other 401 is a bad project key).
    private static func isExpired(_ error: EspressoNotifyError) -> Bool {
        if case .http(let status, let code, _, _) = error { return status == 401 && code == "identity_token_expired" }
        return false
    }
}
