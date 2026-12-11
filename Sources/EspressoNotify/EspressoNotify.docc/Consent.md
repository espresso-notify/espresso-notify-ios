# Consent

Send and store nothing until the user agrees (LGPD, GDPR).

## Overview

Create the configuration with `requireConsent: true`:

```swift
try EspressoNotify.initialize(EspressoConfig(projectId: "pk_YOUR_PROJECT_KEY", requireConsent: true))
// later, when the user accepts your consent dialog:
await EspressoNotify.setConsentGiven(true)
```

While consent is missing the SDK sends no request and keeps nothing on the device but the consent flag: the Keychain holds no device
id, a push token that arrives waits in memory, tracked events wait for consent, and the Notification Service Extension reports no
`received`. When you call ``EspressoNotify/setConsentGiven(_:)`` with `true`, the held token is registered in the same session, the
buffered operations are sent, and the choice is kept in the Keychain across launches. `false` revokes it.

Calls that need the server throw ``EspressoNotifyError/consentRequired`` until consent is given.
