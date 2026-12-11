# Certificate pinning

Opt-in, against the whole validated chain. No pin ships with the SDK.

## Overview

Pinning is off by default. The certificate authority of the API host can change without notice, so the
SDK ships no pin: a wrong built-in pin would cut every installed app off from the API. To pin, pass base64 SPKI SHA-256 hashes:

```swift
EspressoConfig(projectId: "pk_YOUR_PROJECT_KEY",
               pins: ["<base64 hash>", "<backup hash>"],
               requirePinning: true)
```

The SDK validates the server certificate chain first, then takes the SubjectPublicKeyInfo of **each** certificate of the chain
(leaf, intermediates, root) and accepts the connection when any one of them matches a pin. Pinning an intermediate therefore
survives the renewal of the leaf; keep a backup pin for the next intermediate before it is rotated in.

A pin is the base64 of the SHA-256 of the certificate's public key info:

```
openssl x509 -in certificate.pem -pubkey -noout | openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | openssl base64
```

With `requirePinning` on and no pin configured, every request is refused with ``EspressoNotifyError/pinningNotActive`` before it reaches
the network, and the extension sends nothing. A release build also refuses an `http` API address.
