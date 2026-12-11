# Changelog

All notable changes to the Espresso Notify iOS SDK are listed here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the versions follow [Semantic Versioning](https://semver.org/).

## [Unreleased]

## [0.1.0] - 2026-12-11

First release. iOS 15 or later, through Swift Package Manager.

### Added

- Device registration with the APNs token, with retries, token rotation that keeps the device and the user, language and
  time zone, and the device brand and model.
- Notification handling: tap callback with button and typed reply, deep links limited to your allow list, foreground
  presentation options and a per-push hook, action buttons from your project's categories, and silent pushes.
- A Notification Service Extension base class that shows the push image, keeps the thread and reports `received`.
- Events `received`, `opened`, `clicked`, `dismissed`, `converted` and `app_opened`, kept in an encrypted offline queue and
  sent in batches.
- Identity with `identify`, a signed identity token (ES256) with automatic renewal, `unregister` and `forgetDevice`.
- Notification preferences, badge control, provisional authorization and a shortcut to the notification settings.
- Consent gating, `disableSDK` and `enableSDK`, and an erase that leaves no data on the device.
- Optional request signing with a key in the Secure Enclave, certificate pinning and Apple App Attest.
- `capabilities()` diagnostic report, a sample app, privacy manifests and DocC articles.

### Security

- A release build refuses an `http` API address.
- A secret key is refused by the SDK.
- While consent is missing the SDK sends nothing and keeps nothing but the consent flag.
- A failed switch of user signs the previous user out, and their pending events are never credited to the new user.
