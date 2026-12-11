# Opt-out and erasure

Stop the SDK, or erase what it holds.

## Overview

| Call | Effect |
| --- | --- |
| ``EspressoNotify/disableSDK()`` | Stops everything: nothing is sent (not even what an earlier launch left in the queue), no token is registered, the extension reports no `received`. It survives a relaunch. |
| ``EspressoNotify/enableSDK()`` | Turns the SDK back on and registers the token that arrived meanwhile. Consent is not given again. |
| ``EspressoNotify/wipeLocalData()`` | Clears the user data on the phone at once, then erases the device on the server in one request. When the server does not confirm, the device keeps its id and key and the SDK logs one warning. |
| ``EspressoNotify/forgetDevice(identityToken:externalId:)`` | Deletes the device and its data on the server, then clears the phone and starts a new device. Throws when the server refuses. |

### What ``EspressoNotify/wipeLocalData()`` sends

The call clears the user, the identity token, the consent, the queues and the saved settings before it returns, and keeps the
device id, the signing key and the push token. It then makes one `DELETE /v1/devices` with the old device id, signed with the
current key when signing is on, and with the identity token the SDK held for the old user (read before the wipe, kept in memory for
that one request, never stored). It never sends the erase a second time: not at the next ``EspressoNotify/initialize(_:)``, not before
a register. A register called right after the wipe goes out after the answer.

- The server answers 204, or 404 `not_found` (nothing left to erase): the SDK drops the signing key, the device id and the saved push
  token (with `EspressoNotifyFCM` the Firebase token too) and the next register starts a new device.
- Anything else, a timeout or no network: the device keeps its id, key and push token, the SDK logs one warning
  (`device_erase_not_confirmed`) and the device stays on the server. Remove it from your backend with the secret key
  (`DELETE /v1/devices`) or in the dashboard.

Disabling is not erasing: the data already on the phone stays until you erase it. Erasing is not enabling: ``EspressoNotify/wipeLocalData()``
keeps the opt-out.

``EspressoNotify/disableSDK()`` and ``EspressoNotify/enableSDK()`` are the only ways in and out of the disabled state; calls that need
the server throw ``EspressoNotifyError/sdkDisabled`` meanwhile, and the message names ``EspressoNotify/enableSDK()``.
