# Users and devices

Link the device to your user, move it to anonymous on logout, and erase it on request.

## Overview

A device is anonymous until you identify it. ``EspressoNotify/devices`` is the facade (it throws ``EspressoNotifyError/notInitialized``
before ``EspressoNotify/initialize(_:)``).

```swift
let devices = try EspressoNotify.devices

// Login
try await devices.identify(
    externalId: "user-1001",
    user: EspressoNotifyUserTraits(name: "Ana Example"),
    identityToken: tokenFromYourServer,
    metadata: ["plan": "pro"])

// Logout: the device stays, the user and the token are cleared
try await devices.unregister(token: currentToken)
```

### Switching users

To switch users, call `identify` with the new id: that one call moves the device, and `unregister` before it is optional. Before the
call the SDK tries once to send the events still waiting on the device, so they reach the server while the device belongs to the
previous user. The events it cannot send then are deleted and are never credited to the new user; an event tracked while the switch
is under way is kept and sent after it.

If the switch fails, `identify` throws its error and the previous user is signed out: the SDK removes their id and identity token
from the phone and sends one `POST /v1/devices/unregister`. When the server does not confirm it (200, or 404 `token_not_found`),
the SDK tries the sign-out again at the next start and before the next `identify`. This covers every failure of a switch, including
user metadata over 4096 bytes. When the SDK is disabled or waits for consent, the call throws, the previous user is signed out on the
phone, their pending events are deleted, and the sign-out is sent once the SDK may talk to the server again.
``EspressoNotifyDevices/register(token:provider:user:metadata:)`` with a user other than the linked one follows the same rules.

### Identity token

A project can ask for proof that the identifier belongs to whoever sends it. The proof is `identityToken`: a signed token (a JWT,
ES256) that **your server** mints with the private key of the project, with the external id as its subject. The SDK only forwards it,
as `identity_token`, on `register` with a user, `identify`, the erasure and the preferences calls. It keeps the token with the user,
in the Keychain, so a token rotation identifies the user again.

A token expires. Give the SDK a provider once, in ``EspressoConfig/identityTokenProvider``:

```swift
let config = EspressoConfig(
    projectId: "pk_...",
    identityTokenProvider: { externalId in
        try await myServer.identityToken(for: externalId)
    })
```

When the server answers `401` with the code `identity_token_expired`, the SDK calls the provider **once** with the external id,
keeps the new token and sends the call again **once**. Calls of one user that expire together share one provider call. With no
provider, a provider that throws or returns an empty string, a second failure or any other error, the error of the call reaches your
code and nothing is tried again.

**Breaking:** the hash parameter of the earlier build is replaced by `identityToken`, and the SDK no longer sends the old hash field.

### Metadata

``EspressoNotifyDevices/register(token:provider:user:metadata:)`` merges your device metadata over the values the SDK collects (yours
win); ``EspressoNotifyDevices/identify(externalId:user:identityToken:metadata:)`` sends user metadata. Both must hold only JSON values
and at most 4096 bytes serialized; otherwise ``EspressoNotifyError/invalidArgument(_:)`` is thrown and nothing is sent.

### Logout keeps the device

A logout clears the external id and the identity token (whatever the server answers) and **keeps** the device id, the push token and the signing key, so the signed
requests of the next login still match the device of the token.

### Erase

``EspressoNotify/forgetDevice(identityToken:externalId:)`` deletes the device and its data on the server and, when that succeeded, clears
everything the SDK stored on the phone, in memory and on disk, and starts a new device: the signing key, the device id and the push token go
too. A 404 (the server no longer knows the device) clears the phone the same way.
``EspressoNotify/wipeLocalData()`` clears the user data on the phone at once and then erases the device on the server in one request,
with the identity token the SDK held for the user, which it reads before the wipe and never stores. When the server confirms (204, or
404 `not_found`) the key, the device id and the push token go and the next register starts a new device; otherwise the device keeps them,
the SDK logs one warning and the erase is not sent again, so remove the device with your secret key or in the dashboard. The SDK stays
initialized afterwards.

### Preferences

``EspressoNotify/getPreferences(externalId:identityToken:)`` and ``EspressoNotify/setPreferences(_:externalId:identityToken:)`` read
and write the categories a user opted out of (1 to 50 per call, identifiers of 1 to 64 bytes). They carry the identity token and
renew it once like the other calls.
