// `EspressoNotify.attest()`.

import Foundation

extension EspressoNotify {

    /// What the server answered to a device attestation.
    public struct Attestation: Sendable, Equatable {
        /// `true` when the server verified the attestation and flagged the device as attested.
        public let attested: Bool
        /// `production` or `development` (the App Attest environment of the build).
        public let environment: String?

        /// Creates the result the server would send.
        public init(attested: Bool, environment: String?) {
            self.attested = attested
            self.environment = environment
        }
    }

    /// Prove to Espresso Notify that this is a genuine copy of your app on a real Apple device
    /// (Apple App Attest), so a project that requires attestation accepts the identity writes of
    /// this device. Device attestation is part of the ENTERPRISE plan.
    ///
    /// Call it once the device is registered (after the push token reached `handleDidRegister`),
    /// for example at launch. It needs `EspressoConfig.signingEnabled`: the server flags the device's
    /// signing key. The app needs the App Attest capability (entitlement
    /// `com.apple.developer.devicecheck.appattest-environment`).
    ///
    /// - Returns: what the server answered.
    /// - Throws: `EspressoNotifyError.attestationUnavailable(reason)` when the device cannot attest
    ///   (a simulator, no App Attest, Apple's servers down) or the plan does not include it; nothing
    ///   is sent in the first case. What a project does with a device that did not attest depends on
    ///   its `attestation_mode`: `soft` accepts and flags, `hard` refuses. `.notInitialized`,
    ///   `.sdkDisabled`, `.consentRequired` and `.invalidArgument` (no signing, no registered
    ///   device) before any request; the typed `.http` error of a refusal (401 `attestation_failed`,
    ///   412 `attestation_not_configured`).
    @discardableResult
    public static func attest() async throws -> Attestation {
        let runtime = try requireRuntime()
        if await runtime.store.sdkDisabled { throw EspressoNotifyError.sdkDisabled }
        if await runtime.store.needsConsentGate { throw EspressoNotifyError.consentRequired }
        // A simulator or an OS without App Attest answers before anything else is asked of the app.
        guard runtime.appAttest.service.isSupported else {
            throw EspressoNotifyError.attestationUnavailable("app_attest_unsupported")
        }
        guard runtime.config.signingEnabled else {
            throw EspressoNotifyError.invalidArgument(
                "attest() needs EspressoConfig.signingEnabled: the server flags the signing key of the device")
        }
        guard let token = await runtime.store.lastToken, !token.isEmpty,
              let deviceId = await runtime.store.deviceId, !deviceId.isEmpty
        else {
            throw EspressoNotifyError.invalidArgument("the device is not registered yet: call attest() after the push token was registered")
        }
        return try await runtime.appAttest.attest(deviceId: deviceId)
    }
}

/// Runs one attestation after a successful registration when `EspressoConfig.attestAfterRegister` is on.
///
/// The registration returns first: the attestation runs in its own task. Once an attestation succeeded for a
/// device id in this process, and while one is running, nothing more starts. A failure never throws and never
/// carries the text of the error: one warning with the fixed text `attestation_failed`, and the next registration
/// tries again.
final class AfterRegisterAttestation: @unchecked Sendable {
    private let lock = NSLock()
    private var run: (@Sendable () async throws -> Void)?
    private var attestedDevice: String?
    private var running = false

    /// Turns the behaviour on with the call that attests.
    func enable(_ run: @escaping @Sendable () async throws -> Void) {
        lock.withLock { self.run = run }
    }

    /// A registration of `deviceId` succeeded and the SDK may talk to the server.
    func registered(deviceId: String) {
        let work: (@Sendable () async throws -> Void)? = lock.withLock {
            guard let run, attestedDevice != deviceId, !running else { return nil }
            running = true
            return run
        }
        guard let work else { return }
        Task {
            do {
                try await work()
                lock.withLock { attestedDevice = deviceId; running = false }
            } catch {
                lock.withLock { running = false }
                EspressoLog.warn("attestation_failed")
            }
        }
    }
}
