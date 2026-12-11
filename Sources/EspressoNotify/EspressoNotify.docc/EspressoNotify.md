# ``EspressoNotify``

The Espresso Notify iOS SDK: register the device, show and track the pushes you send from the dashboard.

## Overview

The SDK registers an iPhone or iPad with Espresso Notify (with its APNs token), shows the push with its image, buttons and deep link, and reports what
happens to it: received, opened, clicked, dismissed, converted and app opened. It queues what it cannot send, keeps the queue
encrypted, and replays it when the network returns.

Start with <doc:GettingStarted>. The setup that makes images and the `received` report work is <doc:ServiceExtension> and
<doc:AppGroup>.

## Topics

### Setup

- <doc:GettingStarted>
- <doc:ServiceExtension>
- <doc:AppGroup>
- <doc:Firebase>
- ``EspressoNotify``
- ``EspressoConfig``

### Users and devices

- <doc:Identity>
- ``EspressoNotifyDevices``
- ``EspressoNotifyUserTraits``
- ``EspressoNotifyPermissionStatus``

### Taps and links

- <doc:DeepLinks>
- ``EspressoNotifyOpenedEvent``
- ``EspressoNotifySubscription``
- ``EspressoNotificationDelegate``
- ``EspressoNotificationPresentation``

### Privacy and compliance

- <doc:Consent>
- <doc:OptOut>

### Security

- <doc:Attestation>
- <doc:Pinning>

### Errors and logging

- ``EspressoNotifyError``
- ``EspressoNotifyLogLevel``
- ``EspressoLogLevel``
- ``EspressoProvider``
