# Device attestation

Prove with Apple App Attest that a genuine copy of your app runs on a real device.

## Overview

A project can require attestation (and request signing) from the dashboard. Device attestation is part of the ENTERPRISE plan.
``EspressoNotify/attest()`` runs the chain: App Attest key, a single-use challenge from the server, an attestation bound to it, and
the verdict. The server flags the device's signing key, and a project that requires attestation then accepts the identity writes
of this device.

```swift
do {
    let result = try await EspressoNotify.attest()      // .attested, .environment
} catch EspressoNotifyError.attestationUnavailable(let reason) {
    // The device cannot attest, or the plan does not include it; the app keeps working.
}
```

### Attest after register

With `EspressoConfig(attestAfterRegister: true)` the SDK calls ``EspressoNotify/attest()`` once by itself after a registration
succeeded: `devices.register` returns first, nothing runs while consent is missing or the SDK is disabled, and a failure never throws,
it logs one warning with the text `attestation_failed` (the next registration tries again). It is off by default and needs
`signingEnabled: true`; a project in Enforce mode needs it on.

### Requirements

- ``EspressoConfig`` with `signingEnabled: true`, and a registered device (call it after the push token was registered).
- The entitlement `com.apple.developer.devicecheck.appattest-environment` on the app target: `development` while you build from
  Xcode, `production` from the distribution profile. See `Samples/App.entitlements.template`.
- A real device. A simulator, or an OS without App Attest, throws ``EspressoNotifyError/attestationUnavailable(_:)`` with
  `app_attest_unsupported` before any request.

### What a project does with an unattested device

The project's attestation mode decides: `soft` accepts and flags the request, `hard` refuses the identity writes with 401
`attestation_required`. A 402 `feature_not_available` (a plan without attestation) is reported as ``EspressoNotifyError/attestationUnavailable(_:)``
with that reason. Apple attests a key only once, so every call makes a new key; the SDK drops a key whose attestation failed.
